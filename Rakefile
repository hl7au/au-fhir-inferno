require 'rspec/core/rake_task'
require 'jekyll'
RSpec::Core::RakeTask.new(:spec)
task default: :spec

def generate_static(jekyll_config)
  require 'dotenv'
  Dotenv.load(File.join(Dir.pwd, '.env'))

  config = Jekyll.configuration({
    core_base_path: ENV['BASE_PATH'] ? "/#{ENV['BASE_PATH']}/" : '/',
    source: 'web',
    config: jekyll_config
  })

  site = Jekyll::Site.new(config)
  Jekyll::Commands::Build.build(site, config)
end

namespace :db do
  desc 'Apply changes to the database'
  task :migrate do
    require 'inferno/config/application'
    require 'inferno/utils/migration'
    Inferno::Utils::Migration.new.run

    # Local migrations are dev-only (the results.duration_ms prototype), gated by
    # RESULT_DURATION_ENABLED so prod's database schema is left untouched.
    #
    # 001 and 002 built the retired performance monitoring schema and 004 drops it again.
    # They are kept because Sequel's IntegerMigrator refuses to run against a database
    # recorded at a higher version than the files present, so deleting applied migrations
    # would break the dev database. Enabling this flag on a fresh database therefore
    # creates and immediately drops those objects, which is wasteful but correct.
    if ENV['RESULT_DURATION_ENABLED'] == 'true'
      require 'sequel'
      local_dir = File.join(__dir__, 'db', 'migrate')
      if File.directory?(local_dir) && !Dir.glob("#{local_dir}/*.rb").empty?
        db = Sequel.connect(
          adapter:  'postgres',
          host:     ENV.fetch('POSTGRES_HOST', 'localhost'),
          port:     ENV.fetch('POSTGRES_PORT', '5432').to_i,
          database: ENV.fetch('POSTGRES_DB', 'inferno'),
          user:     ENV.fetch('POSTGRES_USER', 'postgres'),
          password: ENV.fetch('POSTGRES_PASSWORD', '')
        )
        Sequel::Migrator.run(db, local_dir, table: :local_schema_migrations)
        db.disconnect
      end
    end

    # The results board's tables, only where the board is enabled. Idempotent, and also
    # run at web boot (config.ru), so an environment that never runs this task still gets
    # them. See lib/inferno_platform_template/results_board/schema.rb.
    if ENV['RESULTS_BOARD_ENABLED'] == 'true'
      require_relative 'lib/inferno_platform_template/results_board/schema'
      InfernoPlatformTemplate::ResultsBoard::Schema.ensure!(Inferno::Application['db.connection'])
    end
  end
end

# Results board operator tasks. Each boots Inferno (the suites are needed for real test
# metadata) and creates the board tables if they are missing, whether or not
# RESULTS_BOARD_ENABLED is set, so a database can be prepared before the flag is turned on.
def boot_results_board
  require 'inferno'
  Inferno::Application.finalize!
  require_relative 'lib/inferno_platform_template/results_board'
  InfernoPlatformTemplate::ResultsBoard::Schema.ensure!
  # Validates every config/board_events file; a broken one stops the task naming the key.
  InfernoPlatformTemplate::ResultsBoard::EventConfig.events
end

def board_event!(id)
  event = InfernoPlatformTemplate::ResultsBoard::EventConfig.find(id.to_s)
  abort "No event #{id} in config/board_events" if event.nil?
  event
end

namespace :board do
  desc 'Seed synthetic demo publishers and entries (idempotent)'
  task :seed_demo do
    boot_results_board
    require_relative 'lib/inferno_platform_template/results_board/demo_seed'
    require_relative 'lib/inferno_platform_template/results_board/event_seed'
    InfernoPlatformTemplate::ResultsBoard::DemoSeed.new.run
    InfernoPlatformTemplate::ResultsBoard::EventSeed.new.run
  end

  desc 'Wipe an event\'s practice attempts, documents and reports now (refused once practice has ended)'
  task :practice_reset, [:event] do |_task, args|
    boot_results_board
    event = board_event!(args[:event])
    wiped = InfernoPlatformTemplate::ResultsBoard::Store.new.practice_reset!(event)
    puts wiped ? "#{event.id}: practice data wiped" : "#{event.id}: already wiped at this moment"
  rescue InfernoPlatformTemplate::ResultsBoard::Store::PracticeOver => e
    abort e.message
  end

  desc 'Write a static archive of an event: rake "board:archive[<event>,<out_dir>]"'
  task :archive, [:event, :out_dir] do |_task, args|
    boot_results_board
    abort 'Give an output directory: rake "board:archive[<event>,<out_dir>]"' if args[:out_dir].to_s.empty?
    files = InfernoPlatformTemplate::ResultsBoard::EventArchive.new(event: board_event!(args[:event]),
                                                                    out_dir: args[:out_dir]).write
    puts "#{files.size} files written to #{args[:out_dir]} (open index.html)"
  end

  desc 'Remove an exchange report as a moderator'
  task :remove_report, [:report_id] do |_task, args|
    boot_results_board
    removed = InfernoPlatformTemplate::ResultsBoard::Store.new.remove_report!(args[:report_id])
    abort "No report #{args[:report_id]}" unless removed
    puts "#{args[:report_id]}: removed"
  end

  desc 'Remove a shared exchange document, and its reports, as a moderator'
  task :remove_document, [:document_id] do |_task, args|
    boot_results_board
    removed = InfernoPlatformTemplate::ResultsBoard::Store.new.remove_document!(args[:document_id])
    abort "No document #{args[:document_id]}" unless removed
    puts "#{args[:document_id]}: removed with its reports"
  end

  desc 'Set a publisher verification level: self_declared, endpoint_verified or organisation_verified'
  task :set_verification, [:slug, :level] do |_task, args|
    boot_results_board
    InfernoPlatformTemplate::ResultsBoard::Store.new.set_verification(args[:slug], args[:level])
    puts "#{args[:slug]}: #{args[:level]}"
  end

  desc 'Withdraw an entry as a moderator (no management token needed)'
  task :withdraw, [:entry_id] do |_task, args|
    boot_results_board
    row = InfernoPlatformTemplate::ResultsBoard::Store.new.withdraw!(args[:entry_id])
    abort "No entry #{args[:entry_id]}" if row.nil?
    puts "#{row[:public_id]}: #{row[:status]}"
  end
end

namespace :web do
  desc 'Generate the static platform web site'
  task :generate do
    generate_static(["web/_config.yml", "web/_config.local.yml"])
  end

  desc 'Generate the static platform web site as prod'
  task :generate_prod do
    generate_static(["web/_config.yml", "web/_config.prod.yml"])
  end

  desc 'Generate the static platform web site as dev'
  task :generate_dev do
    generate_static(["web/_config.yml", "web/_config.dev.yml"])
  end

  desc 'Generate the static platform web site as local'
  task :generate_local do
    generate_static(["web/_config.yml", "web/_config.local.yml"])
  end

  desc 'Generate and serve the static web platform pages'
  task serve: [:generate] do

    sh "jekyll serve --skip-initial-build --no-watch"

  end

  desc 'Generate and serve the static web platform pages as dev'
  task serve_dev: [:generate_dev] do

    sh "jekyll serve --skip-initial-build --no-watch"

  end

  desc 'Generate and serve the static web platform pages as production'
  task serve_prod: [:generate_prod] do

    sh "jekyll serve --skip-initial-build --no-watch"

  end

  desc 'Generate and serve the static web platform pages as local'
  task serve_local: [:generate_local] do

    sh "jekyll serve --skip-initial-build --no-watch"

  end
end
