$:.push File.expand_path("../lib", __FILE__)

# Maintain your gem's version:
require "stagehand/version"

# Describe your gem and declare its dependencies:
Gem::Specification.new do |s|
  s.name        = "combinaut_stagehand"
  s.version     = Stagehand::VERSION
  s.authors     = ["Nicholas Jakobsen", "Ryan Wallace"]
  s.email       = ["nicholas@combinaut.com", "ryan@combinaut.com"]
  s.homepage    = "https://github.com/combinaut/stagehand"
  s.summary     = "Simplify the management of a sandbox database that can sync content to a production database"
  s.description = "Simplify the management of a sandbox database that can sync content to a production database. Content changes can be bundled to allow partial syncs of the database."
  s.license     = "MIT"

  s.metadata = {
    "allowed_push_host" => "https://rubygems.pkg.github.com/combinaut",
    "github_repo" => "ssh://github.com/combinaut/stagehand"
  }

  s.files = Dir["{app,config,db,lib}/**/*", "MIT-LICENSE", "Rakefile", "README.rdoc"]

  s.add_dependency 'rails', '>= 7.0', '< 8.2'
  s.add_dependency 'mysql2'
  s.add_dependency 'ruby-graphviz'

  s.add_development_dependency 'rspec-rails', '>= 6.0', '< 8.0'
  s.add_development_dependency 'database_cleaner'
end
