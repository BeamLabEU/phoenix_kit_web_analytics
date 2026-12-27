defmodule PhoenixKitWebAnalytics.ConsoleItemsTest do
  @moduledoc """
  What Web Analytics shares with a PhoenixKit Console: the declarations, and collectors
  returning the shapes their kinds take, on today's events. Through the console package's
  own reader: `console_items_reader_test.exs`.
  """
  use PhoenixKitWebAnalytics.DataCase, async: false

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
end
