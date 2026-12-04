require 'sequel'

module InfernoPlatformTemplate
  # Migrations for tables the platform owns, run by `rake db:migrate` (the chart's
  # run-migrations init container) after Inferno's own. Separate directory and version
  # table so they never collide with Inferno's numbering or the dev-only local chain.
  module PlatformMigrations
    DIRECTORY = File.expand_path('../../db/platform_migrate', __dir__)
    TABLE = :platform_schema_migrations

    def self.run(db)
      Sequel.extension :migration
      Sequel::Migrator.run(db, DIRECTORY, table: TABLE)
    end
  end
end
