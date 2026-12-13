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

task :default => :test
