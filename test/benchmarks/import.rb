# Imports bin locations with Arcie, as new records and then again as updates, exports them, and
# imports a slice of them a row at a time (find_or_initialize_by and save!), as an import is
# often written, for comparison. Prints each step's rows per second, with the database, Ruby,
# Rails and the machine. Run with `bundle exec rake bench` (ROWS=100000 by default,
# BASELINE_ROWS=10000), or `rake bench:all` for every database of the environment.
require "benchmark"
require "csv"
require "etc"
require "stringio"
require "active_record"
require "arcie"

$LOAD_PATH.unshift(File.expand_path("..", __dir__))
require "models"

ActiveRecord::Base.logger = nil

rows = Integer(ENV.fetch("ROWS", "100000"))
baseline_rows = [Integer(ENV.fetch("BASELINE_ROWS", "10000")), rows].min
connection = ActiveRecord::Base.connection

version = case connection.adapter_name
when /sqlite/i then "SQLite #{connection.select_value("SELECT sqlite_version()")}"
when /postgres/i then connection.select_value("SHOW server_version").then { |number| "PostgreSQL #{number[/\A[\d.]+/]}" }
else connection.select_value("SELECT VERSION()").then { |number| number.include?("MariaDB") ? "MariaDB #{number[/\A[\d.]+/]}" : "MySQL #{number[/\A[\d.]+/]}" }
end

account = Account.create!(name: "Benchmark")
location = Location.create!(id: "benchmark", account: account, name: "Benchmark warehouse")

# A bin per zone, walkway, aisle, rack, shelf and section, as a warehouse numbers them
csv = CSV.generate do |out|
  out << %w[location_id name purpose zone walkway aisle rack shelf section bin]
  rows.times do |index|
    zone, rest = index.divmod(20_000)
    walkway, rest = rest.divmod(2_000)
    aisle, rest = rest.divmod(200)
    rack, rest = rest.divmod(20)
    shelf, section = rest.divmod(4)
    purpose = index.even? ? "picking" : "storage"
    out << [location.id, format("%02d%02d%02d%02d-%d%d", zone, walkway, aisle, rack, shelf, section), purpose, zone, walkway, aisle, rack, shelf, section, index]
  end
end

results = []
measure = lambda do |label, count, &block|
  GC.start
  seconds = Benchmark.realtime(&block)
  results << [label, count, seconds]
end

begin
  BinLocation.delete_all
  importer = nil
  measure.call("Import, new records", rows) { (importer = Arcie::Importer.new(BinLocation)).import(StringIO.new(csv)) }
  raise "imported #{importer.imported_count} of #{rows}" unless importer.inserted_count == rows

  updated = csv.gsub(",picking,", ",reserve,")
  measure.call("Import, the same rows again (updates)", rows) { (importer = Arcie::Importer.new(BinLocation)).import(StringIO.new(updated)) }
  raise "updated #{importer.updated_count} of #{rows}" unless importer.updated_count == rows

  measure.call("Export", rows) { Arcie::Importer.new(BinLocation).export(StringIO.new) }

  BinLocation.delete_all
  slice = CSV.parse(csv, headers: true).first(baseline_rows)
  measure.call("Row at a time, new records (find_or_initialize_by, save!)", baseline_rows) do
    slice.each { |row| BinLocation.find_or_initialize_by(location_id: row["location_id"], name: row["name"]).update!(row.to_h.except("location_id", "name")) }
  end
  measure.call("Row at a time, the same rows again (updates)", baseline_rows) do
    slice.each { |row| BinLocation.find_or_initialize_by(location_id: row["location_id"], name: row["name"]).update!(row.to_h.except("location_id", "name").merge("purpose" => "reserve")) }
  end
ensure
  BinLocation.delete_all
  Location.where(id: location.id).delete_all
  Account.where(id: account.id).delete_all
end

puts "#{version}, Ruby #{RUBY_VERSION}, Rails #{ActiveRecord.version}, #{Etc.nprocessors} CPUs (#{RbConfig::CONFIG["host_cpu"]}), batches of 1,000 rows"
results.each do |label, count, seconds|
  puts format("  %-58s %9s rows %7.2f s %9s rows/s", label, count.to_s.reverse.scan(/\d{1,3}/).join(",").reverse, seconds, (count / seconds).round.to_s.reverse.scan(/\d{1,3}/).join(",").reverse)
end
