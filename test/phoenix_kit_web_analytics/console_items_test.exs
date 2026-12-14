defmodule PhoenixKitWebAnalytics.ConsoleItemsTest do
  @moduledoc """
  What Web Analytics shares with a PhoenixKit Console: valid declarations (checked through
  core's own normalizer when the core has the console agent) and collectors returning the
  shapes their kinds take, on today's events.
  """
  use PhoenixKitWebAnalytics.DataCase, async: false

  alias PhoenixKit.ConsoleAgent.Items, as: AgentItems
  alias PhoenixKitWebAnalytics.ConsoleItems

  test "every item is business data, keyed under the module and declared validly" do
    items = PhoenixKitWebAnalytics.console_items()
    reports? = function_exported?(AgentItems, :answer, 3)
    assert length(items) == if(reports?, do: 8, else: 7)
    assert Enum.all?(items, &String.starts_with?(&1.key, "web_analytics."))
    assert Enum.all?(items, &(&1.sensitivity == :business))
    refute Enum.any?(items, &Map.get(&1, :personal_data))
  end

  # Decided at compile time, like the encoding test below: a runtime `if` still compiles
  # the call, which warns of an undefined module against a core without the console agent.
  if Code.ensure_loaded?(AgentItems) do
    test "core's own normalizer accepts every item" do
      items = PhoenixKitWebAnalytics.console_items()
      normalized = Enum.flat_map(items, &AgentItems.normalize(&1, "web_analytics"))
      assert length(normalized) == length(items)
    end
  end

  test "the collectors count today's traffic in the shapes of their kinds" do
    session = Ecto.UUID.generate()
    insert_event(%{visitor_id: "alice", session_id: session, path: "/"})
    insert_event(%{visitor_id: "alice", session_id: session, path: "/pricing"})
    insert_event(%{visitor_id: "bob", path: "/"})

    assert ConsoleItems.visitors_now() == 2
    assert ConsoleItems.pageviews_today() == 3

    summary = Map.new(ConsoleItems.summary_7d())
    assert summary["Visitors"] == 2
    assert summary["Page views"] == 3

    %{points: points, window: "30d"} = ConsoleItems.visitors_30d()
    assert {%Date{}, 2} = List.last(points)
    assert length(points) >= 30

    %{columns: ["Page", "Views", "Visitors"], rows: [["/", 2, 2] | _]} =
      ConsoleItems.top_pages_7d()

    assert %{columns: ["Referrer", "Views", "Visitors"], rows: rows} =
             ConsoleItems.top_referrers_7d()

    assert is_list(rows)
  end

  if Code.ensure_loaded?(AgentItems) do
    test "core encodes every collector's value without an error" do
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
  end
end
