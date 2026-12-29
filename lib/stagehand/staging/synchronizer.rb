module Stagehand
  module Staging
    module Synchronizer
      extend self
      mattr_accessor :schemas_match

      BATCH_SIZE = 1000
      ENTRY_SYNC_ORDER = [:delete, :update, :insert].freeze

      # Immediately sync the changes from the block, preconfirming all changes
      # The block is wrapped in a transaction to prevent changes to records while being synced
      def sync_now!(*args, **opts, &block)
        sync_now(*args, **opts, preconfirmed: true, &block)
      end

      # Immediately attempt to sync the changes from the block if possible
      # The block is wrapped in a transaction to prevent changes to records while being synced
      def sync_now(subject_record = nil, preconfirmed: false, **opts, &block)
        raise SyncBlockRequired unless block_given?

        Rails.logger.info "Syncing Now (preconfirmed: #{preconfirmed})"
        Database.transaction do
          commit = Commit.capture(subject_record, &block)
          next unless commit # If the commit was empty don't continue
          checklist = Checklist.new(commit.entries)
          sync_checklist(checklist, **opts) if preconfirmed || !checklist.requires_confirmation?
        end
      end

      def auto_sync(polling_delay = 5.seconds, **opts)
        loop do
          Rails.logger.info "Autosyncing"
          sync(BATCH_SIZE, **opts)
          sleep(polling_delay) if polling_delay
        rescue Database::NoRetryError => e
          Rails.logger.info "Autosyncing encountered a NoRetryError"
        end
      end

      def sync(limit = nil, **opts)
        ActiveSupport::Notifications.instrument('sync.stagehand') do
          perform_sync(limit, **opts)
        end
      end

      def sync_all(**opts)
        loop do
          entries = CommitEntry.order(entry_sync_order_sql).limit(BATCH_SIZE).to_a
          break unless entries.present?

          latest_entries = entries.uniq(&:key)
          latest_entries.each {|entry| sync_entry(entry, :callbacks => :sync, **opts) }
          Rails.logger.info "Synced #{latest_entries.count} entries"

          deleted_count = delete_without_range_locks(CommitEntry.matching(latest_entries))
          Rails.logger.info "Removed #{deleted_count - latest_entries.count} stale entries"
        end
      end

      # Copies all the affected records from the staging database to the production database
      def sync_record(record, **opts)
        sync_checklist(Checklist.new(record), **opts)
      end

      def sync_checklist(checklist, **opts)
        Database.transaction do
          subject_entry_ids = checklist.subject_entries.map(&:id).to_set
          checklist.syncing_entries.each do |entry|
            if subject_entry_ids.include?(entry.id)
              sync_entry(entry, :callbacks => [:sync, :sync_as_subject], **opts)
            else
              sync_entry(entry, :callbacks => [:sync, :sync_as_affected], **opts)
            end
          end

          delete_without_range_locks(checklist.affected_entries)
        end
      end

      private

      def perform_sync(limit = nil, **opts)
        synced_count = 0
        deleted_count = 0

        Rails.logger.info "Syncing"

        Database.with_staging_connection do
          iterate_autosyncable_entries do |entry|
            sync_entry(entry, :callbacks => :sync, **opts)
            synced_count += 1

            scope = CommitEntry.matching(entry).not_in_progress
            scope = scope.save_operations unless entry.delete_operation?
            deleted_count += delete_without_range_locks(scope)

            :stop if synced_count == limit
          end
        end

        Rails.logger.info "Synced #{synced_count} entries"
        Rails.logger.info "Removed #{deleted_count} stale entries"

        return synced_count
      end

      # Lazily iterate through millions of commit entries
      # Returns commit entries in ID descending order
      def iterate_autosyncable_entries(&block)
        current = CommitEntry.maximum(:id).to_i

        while entries = autosyncable_entries("id <= #{current}").limit(BATCH_SIZE).order(entry_sync_order_sql).to_a.presence do
          stop_requested = with_confirmed_autosyncability(entries.uniq(&:key), &block)
          break if stop_requested
          current = entries.last.try(:id).to_i - 1
        end
      end

      # Executes the code in the block if the record referred to by the entry is in fact, autosyncable.
      # This confirmation is used to guard against writes to the record that occur after loading an initial list of
      # entries that are autosyncable, but before the record is actually synced. To prevent this, a lock on the record
      # is acquired and then the record's autosync eligibility is rechecked before calling the block.
      def with_confirmed_autosyncability(entries, &block)
        entries = Array.wrap(entries)
        return false unless entries.present?

        stop_requested = false

        Database.transaction do
          # Lock the records so nothing can update them after we confirm autosyncability
          acquire_record_locks(entries)

          # Execute the block for each entry we've confirm autosyncability
          confirmed_ids = Set.new(autosyncable_entries.where(:id => entries).pluck(:id))

          entries.each do |entry|
            next unless confirmed_ids.include?(entry.id)

            if block.call(entry) == :stop
              stop_requested = true
              break
            end
          end
        end

        stop_requested
      end

      # Does not actually acquire a lock, instead it triggers a 'first read' so the transaction will ensure subsequent
      # reads of the locked rows return the same value, even if modified outside of the transaction
      def acquire_record_locks(entries)
        entries.each(&:record)
      end

      def autosyncable_entries(scope = nil)
        entries = CommitEntry.content_operations.where(scope)
        if Configuration.ghost_mode?
          entries = entries.not_in_progress
        else
          entries = entries.with_uncontained_keys
        end
        return entries
      end

      def sync_entry(entry, callbacks: false)
        raise SchemaMismatch unless schemas_match?

        run_sync_callbacks(entry, callbacks) do
          next unless entry.content_operation? # Only sync records from content operations because those are the only rows that have changes
          next if Configuration.single_connection? # Avoid deadlocking if the databases are the same. There is nothing to sync because there is only a single database

          Rails.logger.info "Synchronizing #{entry.table_name} #{entry.record_id} (#{entry.operation})"

          if entry.delete_operation?
            Production.delete(entry)
          elsif entry.save_operation?
            Production.save(entry)
          end

          Rails.logger.info "Synchronized #{entry.table_name} #{entry.record_id} (#{entry.operation})"
        end
      end

      def entry_sync_order_sql
        @entry_sync_order_sql ||= Arel.sql(ActiveRecord::Base.send(:sanitize_sql_for_order, [Arel.sql('FIELD(operation, ?), id ASC'), ENTRY_SYNC_ORDER])).freeze
      end

      def schemas_match?
        return schemas_match unless schemas_match.nil?
        self.schemas_match = Database.staging_database_versions == Database.production_database_versions
        return schemas_match
      end

      def run_sync_callbacks(entry, callbacks, &block)
        callbacks = Array.wrap(callbacks.presence).dup
        return block.call unless callbacks.present? && entry.record

        entry.record.run_callbacks(callbacks.shift) do
          run_sync_callbacks(entry, callbacks, &block)
        end
      end

      # Deletes records without acquiring range locks which have a higher likelihood of causing a deadlock.
      # See https://dev.mysql.com/doc/refman/5.6/en/innodb-locks-set.html for info on locks set by SQL statements.
      def delete_without_range_locks(commit_entries)
        ids = commit_entries.pluck(:id)
        ids.in_groups_of(1000, false) do |batch|
          CommitEntry.delete(batch)
        end

        return ids.length
      end
    end
  end

  # EXCEPTIONS

  class SyncBlockRequired < StandardError; end
  class SchemaMismatch < StandardError; end
end
