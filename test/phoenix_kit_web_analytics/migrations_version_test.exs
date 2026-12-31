defmodule PhoenixKitWebAnalytics.MigrationsVersionTest do
  @moduledoc """
  How the chain reads its installed version, through core's
  `PhoenixKit.Migrations.ModuleChain`: a missing table, each marker form, and a
  table without a marker. These are the answers the module's own reader gave
  before it moved to core, so an installed site reads the same version.

  One difference is deliberate: a comment that is not a bare number. The old
  runtime reader parsed it with `String.to_integer/1`, which raised, and its
  `rescue _ -> 0` turned that into 0 ("not installed"). It now reads as 1, as
  a table without a comment always did.
  """
  use PhoenixKitWebAnalytics.DataCase, async: false

  alias PhoenixKitWebAnalytics.Migrations, as: Chain
  alias PhoenixKitWebAnalytics.Test.Repo, as: VersionRepo

  @moduletag :integration
  @moduletag :needs_unreleased_core

  @prefix "pk_mc_version_test"
  @table "phoenix_kit_web_analytics_events"

  setup do
    VersionRepo.query!("CREATE SCHEMA #{@prefix}")
    :ok
  end

  defp create_version_table(comment) do
    VersionRepo.query!("CREATE TABLE #{@prefix}.#{@table} (id integer)")

    if comment do
      VersionRepo.query!("COMMENT ON TABLE #{@prefix}.#{@table} IS '#{comment}'")
    end
  end

  test "a schema without the version table reads 0" do
    assert Chain.migrated_version_runtime(prefix: @prefix) == 0
    assert Chain.migrated_version_runtime(%{prefix: @prefix}) == 0
  end

  for {comment, expected} <- [
        {nil, 1},
        {"11", 11},
        {"1", 1},
        {"0", 1},
        {"not a version", 1},
        {"11 ", 1}
      ] do
    test "a version table commented #{inspect(comment)} reads #{expected}" do
      create_version_table(unquote(comment))
      assert Chain.migrated_version_runtime(prefix: @prefix) == unquote(expected)
    end
  end

  test "the test database's own install reads the current version" do
    assert Chain.migrated_version_runtime() == Chain.current_version()
  end

  test "an invalid prefix raises instead of reading 0" do
    assert_raise ArgumentError, fn -> Chain.migrated_version_runtime(prefix: "bad prefix") end
  end
end
