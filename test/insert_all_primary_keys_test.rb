# frozen_string_literal: true

require "test_helper"

class InsertAllPrimaryKeysTest < ActiveSupport::TestCase
  # Rails main's values_list: the primary keys looked up once, before the loop
  class FixedBuilder
    def values_list
      pks = primary_keys

      insert_all.map_key_with_value do |key, value|
        pks.include?(key) ? nil : value
      end
    end
  end

  # Rails 8.1's: looked up for every value
  class UnfixedBuilder
    def values_list
      insert_all.map_key_with_value do |key, value|
        primary_keys.include?(key) ? nil : value
      end
    end

    def primary_keys
    end
  end

  test "it's applied while Rails looks the primary keys up per value" do
    assert_equal Arcie::InsertAllPrimaryKeys.needed?, Arcie::InsertAllPrimaryKeys.applied?
  end

  test "it's needed for a values_list that looks the primary keys up per value, not once" do
    assert Arcie::InsertAllPrimaryKeys.needed?(UnfixedBuilder.instance_method(:values_list))
    assert_not Arcie::InsertAllPrimaryKeys.needed?(FixedBuilder.instance_method(:values_list))
  end

  test "it isn't needed when Rails' values_list can't be found or read" do
    assert_not Arcie::InsertAllPrimaryKeys.needed?(Object.new.method(:inspect).unbind)
  end

  test "an insert looks the primary keys up once" do
    skip "Rails looks them up once itself" unless Arcie::InsertAllPrimaryKeys.applied?

    insert_all = ActiveRecord::InsertAll.new(Account.all, Account.connection, [{name: "Test account"}], on_duplicate: :skip)
    assert_equal ["id"], insert_all.primary_keys
    assert_same insert_all.primary_keys, insert_all.primary_keys
  end
end
