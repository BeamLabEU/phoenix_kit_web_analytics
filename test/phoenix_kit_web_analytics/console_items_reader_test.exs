# The reader of `console_items/0` is the phoenix_kit_console package's site side
# (`PhoenixKitConsole.Agent.Items`), which is no dependency of this module: these tests
# compile only when a local checkout is in the build (PHOENIX_KIT_CONSOLE_PATH, see
# test_helper.exs), and are listed as excluded otherwise.
if Code.ensure_loaded?(PhoenixKitConsole.Agent.Items) do
  defmodule PhoenixKitWebAnalytics.ConsoleItemsReaderTest do
    @moduledoc "Web Analytics' items through the console package's own reader."
    use PhoenixKitWebAnalytics.DataCase, async: false

    alias PhoenixKitConsole.Agent.Items, as: AgentItems

    test "the console package's normalizer accepts every item" do
      items = PhoenixKitWebAnalytics.console_items()
      normalized = Enum.flat_map(items, &AgentItems.normalize(&1, "web_analytics"))
      assert length(normalized) == length(items)
    end

    test "the console package encodes every collector's value without an error" do
      insert_event(%{visitor_id: "alice", path: "/"})

      encoded =
        PhoenixKitWebAnalytics.console_items()
        |> Enum.flat_map(&AgentItems.normalize(&1, "web_analytics"))
        |> AgentItems.collect_all()
        |> Map.new()

      for {key, item} <- encoded do
        refute Map.has_key?(item, "error"), "#{key}: #{inspect(item)}"
      end

      assert encoded["web_analytics.top_pages_7d"]["data"]["rows"] == [["/", 1, 1]]
    end

    # The report's whole path on the site, through the package's own answer: switched on per link,
    # run under its timeout, and checked as JSON under its size cap.
    test "the console package answers the report item once it is switched on, and refuses it otherwise" do
      insert_event(%{visitor_id: "alice", path: "/"})

      items =
        PhoenixKitWebAnalytics.console_items()
        |> Enum.flat_map(&AgentItems.normalize(&1, "web_analytics"))

      on = %PhoenixKitConsole.Agent.Link{
        settings: %{"items" => %{"web_analytics.reports" => true}}
      }

      off = %PhoenixKitConsole.Agent.Link{settings: %{}}

      assert {:ok, %{"v" => 1, "overview" => %{"pageviews" => 1}, "plain" => [_ | _]}} =
               AgentItems.answer(on, "web_analytics.reports", %{"period" => "today"}, items)

      assert {:error, :not_shared} =
               AgentItems.answer(off, "web_analytics.reports", %{"period" => "today"}, items)
    end
  end
else
  defmodule PhoenixKitWebAnalytics.ConsoleItemsReaderTest do
    use ExUnit.Case, async: true

    @tag :needs_phoenix_kit_console
    test "the console package's reader accepts, collects and answers every item" do
      flunk("excluded without PHOENIX_KIT_CONSOLE_PATH")
    end
  end
end
