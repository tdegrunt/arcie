require "bundler/gem_tasks"
require "rake/testtask"

task :normalize_test_line_number do
  next unless ENV["TEST"]&.match?(/_test\.rb:\d+\z/)

  test_file, line_number = ENV["TEST"].split(":", 2)
  test_name = test_name_at_line(test_file, line_number.to_i)

  if File.file?(test_file)
    ENV["TEST"] = test_file
    ENV["TESTOPTS"] = [ENV["TESTOPTS"], "--name=#{test_name}"].compact.join(" ") if test_name
  end
end

def test_name_at_line(test_file, line_number)
  return unless File.file?(test_file)

  File.readlines(test_file).first(line_number).reverse_each do |line|
    return "test_#{$1.gsub(/\s+/, "_")}" if line =~ /^\s*test\s+["'](.+)["']\s+do/
    return $1 if line =~ /^\s*def\s+(test_\S+)/
  end

  nil
end

Rake::TestTask.new(:test) do |t|
  t.deps << :normalize_test_line_number
  t.libs << "test"
  t.libs << "lib"
  t.test_files = FileList["test/**/*_test.rb"]
end

# The tests on each database: SQLite in memory, and the ones the environment has (POSTGRESQL_URL, MYSQL_URL,
# MARIADB_URL, see .devcontainer/docker-compose.yml)
DATABASES = {sqlite: nil, postgresql: "POSTGRESQL_URL", mysql: "MYSQL_URL", mariadb: "MARIADB_URL"}

namespace :test do
  DATABASES.each do |database, url_variable|
    desc "Run the tests on #{database}"
    task database do
      url = url_variable && ENV.fetch(url_variable) { abort "#{url_variable} isn't set: run this in the environment (bin/de exec)" }
      sh({"DATABASE_URL" => url}, "bundle", "exec", "rake", "test")
    end
  end

  desc "Run the tests on every database, and say which fail"
  task :all do
    failed = DATABASES.keys.reject do |database|
      puts "== #{database}"
      system("bundle", "exec", "rake", "test:#{database}")
    end
    abort "Failed on #{failed.join(", ")}" if failed.any?
  end
end

desc "Benchmark imports and exports on the database of DATABASE_URL (SQLite in a file by default)"
task :bench do
  env = ENV["DATABASE_URL"] ? {} : {"DATABASE_URL" => "sqlite3:tmp/bench.sqlite3"}
  sh(env, "ruby", "-Ilib", "test/benchmarks/import.rb")
end

namespace :bench do
  desc "Benchmark imports and exports on every database of the environment"
  task :all do
    DATABASES.each do |database, url_variable|
      sh({"DATABASE_URL" => url_variable ? ENV.fetch(url_variable) : "sqlite3:tmp/bench.sqlite3"}, "ruby", "-Ilib", "test/benchmarks/import.rb")
    end
  end
end

task default: :test
