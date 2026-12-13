source "https://rubygems.org"

git_source(:github) {|repo_name| "https://github.com/#{repo_name}" }

# Specify your gem's dependencies in arcie.gemspec
gemspec

# Drivers for running the tests on PostgreSQL, MySQL and MariaDB (test/compose.yml), installed with
# BUNDLE_WITH=databases
group :databases, optional: true do
  gem "pg"
  gem "trilogy"
end
