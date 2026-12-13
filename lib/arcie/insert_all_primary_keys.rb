require "active_record"

module Arcie
  # Rails 8.1 looks the table's primary keys up in the schema cache again for every value it inserts
  # (+InsertAll::Builder#values_list+ calls +primary_keys.include?+ per value); Rails main looks them up once per
  # insert ("Lift primary_keys out of loop"). Until a release has that, Arcie remembers them per insert, which makes
  # upserting 20-25% faster.
  #
  # It's applied only while Rails' +values_list+ still calls +primary_keys+ per value, read from its source: once Rails
  # has the fix, or never had the call (before 8.1), it isn't applied, and can be removed.
  module InsertAllPrimaryKeys
    def primary_keys
      @primary_keys ||= super
    end

    # Whether Rails' +values_list+ calls +primary_keys.include?+ (per value, inside its loop)
    def self.needed?(values_list = nil)
      values_list ||= ActiveRecord::InsertAll::Builder.instance_method(:values_list)
      file, line = values_list.source_location
      lines = File.readlines(file)[(line - 1)..]
      indent = lines.first[/\A */]
      length = lines.drop(1).index { |source| source.start_with?("#{indent}end") }.to_i + 1
      lines.first(length).join.include?("primary_keys.include?")
    rescue NameError, TypeError, SystemCallError
      false
    end

    def self.apply
      return if applied? || !needed?

      ActiveRecord::InsertAll.prepend(self)
    end

    def self.applied?
      ActiveRecord::InsertAll.include?(self)
    end
  end
end

ActiveSupport.on_load(:active_record) { Arcie::InsertAllPrimaryKeys.apply }
