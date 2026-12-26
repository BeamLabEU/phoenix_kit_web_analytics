defmodule PhoenixKitWebAnalytics.ConsoleItemsTest do
  @moduledoc """
  What Web Analytics shares with a PhoenixKit Console: valid declarations (checked through
  core's own normalizer) and collectors returning the shapes their kinds take, on today's
  events.
  """
  use PhoenixKitWebAnalytics.DataCase, async: false

  alias PhoenixKit.ConsoleAgent.Items, as: AgentItems
  alias PhoenixKitWebAnalytics.ConsoleItems

  test "every item is business data, keyed under the module and declared validly" do
    items = PhoenixKitWebAnalytics.console_items()
    assert length(items) == 8
    # The console shows a title bare, so it names the module.
    assert [%{kind: :report, key: "web_analytics.reports", title: "Web Analytics reports"} | _] =
             items

    assert Enum.all?(items, &String.starts_with?(&1.key, "web_analytics."))
    assert Enum.all?(items, &(&1.sensitivity == :business))
    refute Enum.any?(items, &Map.get(&1, :personal_data))
  end

  test "core's own normalizer accepts every item" do
    items = PhoenixKitWebAnalytics.console_items()
    normalized = Enum.flat_map(items, &AgentItems.normalize(&1, "web_analytics"))
    assert length(normalized) == length(items)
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
    # The Overview's names for the same figures.
    assert Map.has_key?(summary, "Visits") and Map.has_key?(summary, "Avg. visit")
    refute Map.has_key?(summary, "Sessions")

    %{points: points, window: "30d"} = ConsoleItems.visitors_30d()
    assert {%Date{}, 2} = List.last(points)
    assert length(points) >= 30

    %{columns: ["Page", "Page views", "Visitors"], rows: [["/", 2, 2] | _]} =
      ConsoleItems.top_pages_7d()

    assert %{columns: ["Referrer", "Page views", "Visitors"], rows: rows} =
             ConsoleItems.top_referrers_7d()

    assert is_list(rows)
  end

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

  # The report's whole path on the site, through core's own answer: switched on per link,
  # run under core's timeout, and checked as JSON under core's size cap.
  test "core answers the report item once it is switched on, and refuses it otherwise" do
    insert_event(%{visitor_id: "alice", path: "/"})

    items =
      PhoenixKitWebAnalytics.console_items()
      |> Enum.flat_map(&AgentItems.normalize(&1, "web_analytics"))

    on = %PhoenixKit.ConsoleAgent.Link{settings: %{"items" => %{"web_analytics.reports" => true}}}
    off = %PhoenixKit.ConsoleAgent.Link{settings: %{}}

    assert {:ok, %{"v" => 1, "overview" => %{"pageviews" => 1}, "plain" => [_ | _]}} =
             AgentItems.answer(on, "web_analytics.reports", %{"period" => "today"}, items)

    assert {:error, :not_shared} =
             AgentItems.answer(off, "web_analytics.reports", %{"period" => "today"}, items)
  end
end
