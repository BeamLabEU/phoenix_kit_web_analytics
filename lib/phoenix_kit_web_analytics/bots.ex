defmodule PhoenixKitWebAnalytics.Bots do
  @moduledoc """
  The Bots page's queries, and marking bots by hand. The visitors a profile is kept for
  (`PhoenixKitWebAnalytics.Profiles`), ranked by how much they look like a
  bot (`PhoenixKitWebAnalytics.BotScore`), one by one or grouped by what
  several of them share — a network, a subnet, an address, a device, a
  User-Agent.

  Grouping is what makes a decision possible: one visitor with a hosting
  address is a guess, four hundred from the same network with the same
  device hash is a scraper.

  Every query degrades to an empty result and logs, like the reports.

  ## Marking bots by hand

  When the rules missed a bot — a scraper found in the logs, a rule added
  after the fact — `mark/3` flags its stored events and rebuilds the daily
  rollups they were counted in, and `judge_no_js/3` runs the no-JavaScript
  judgement over a past period. Both are only ever run when called and take
  `dry_run: true` to see what they would change; a run that changes
  something logs an activity entry, a dry run none:

      Bots.mark(["visitor-id", ...], "scraper", note: "blocked on 2026-12-27")
      Bots.mark({:sessions, [session_id]}, "scraper")
      Bots.mark(from(e in Event, where: e.path == "/feed" and e.browser == "Chrome"), "scraper",
        from: ~D[2026-12-01], to: ~D[2026-12-27])
      Bots.judge_no_js(~U[2026-12-01 00:00:00Z], ~U[2026-12-27 00:00:00Z])

  ## Filter

      %{
        days: 7,              # last seen within; 0 = whenever
        level: :all,          # :all | :suspicious | :likely — the score's floor
        asn: nil,             # narrow to a network number
        subnet: nil,          # … a subnet ("203.0.113.0/24")
        ip: nil,              # … a stored address
        device: nil,          # … a device hash
        agent: nil            # … a User-Agent, by its MD5
      }
  """

  import Ecto.Query

  require Logger

  alias PhoenixKitWebAnalytics.BotScore
  alias PhoenixKitWebAnalytics.BotSignals
  alias PhoenixKitWebAnalytics.Profiles
  alias PhoenixKitWebAnalytics.Retention
  alias PhoenixKitWebAnalytics.Schemas.Event
  alias PhoenixKitWebAnalytics.Schemas.VisitorProfile

  # A bot reason a host chooses: short, plain, lowercase — it becomes a row
  # of the permanent daily bot rollup, and part of an element ID on the
  # reports. The same pattern runs in SQL (`Dimensions.bots/1`).
  # (The rollup's column holds 20 characters.)
  @reason_pattern "^[a-z0-9][a-z0-9_-]{0,19}$"
  @reason_regex ~r/^[a-z0-9][a-z0-9_-]{0,19}$/
  # Names the rollup already gives a meaning of its own.
  @reserved_reasons ["user_agent", "other"]
  # The module's own rules: `mark/3` leaves them to the rules.
  @rule_reasons ["no_js", "rate", "webdriver", "prefetch"]

  @groups [:network, :subnet, :ip, :device, :agent]
  @levels [:all, :suspicious, :likely]
  @default_limit 100
  @module_key "web_analytics"
  @max_note 500

  @type filter :: %{optional(atom()) => term()}

  @typedoc """
  Whose events `mark/3` flags: visitor IDs (a list, or `{:visitors, ids}`),
  visit IDs (`{:sessions, ids}`), or any query over
  `PhoenixKitWebAnalytics.Schemas.Event`.
  """
  @type target ::
          [String.t()]
          | {:visitors, [String.t()]}
          | {:sessions, [Ecto.UUID.t()]}
          | Ecto.Queryable.t()

  @typedoc "What `mark/3` and `judge_no_js/3` changed (or, on a dry run, would)."
  @type outcome :: %{
          required(:days) => [Date.t()],
          optional(:events) => non_neg_integer(),
          optional(:visits) => non_neg_integer(),
          optional(:rebuilt) => [Date.t()],
          optional(:skipped) => [Date.t()],
          optional(:failed) => [Date.t()],
          optional(:dry_run) => true
        }

  @doc "What visitors can be grouped by."
  @spec groups() :: [atom()]
  def groups, do: @groups

  @doc "The score floors a list can be narrowed to."
  @spec levels() :: [atom()]
  def levels, do: @levels

  @doc "The filter with nothing narrowed: the last week, every score."
  @spec default_filter() :: filter()
  def default_filter,
    do: %{days: 7, level: :all, asn: nil, subnet: nil, ip: nil, device: nil, agent: nil}

  @doc """
  The profiles matching `filter`, the likeliest bots first, then the latest
  seen. `:limit` (#{@default_limit} by default).
  """
  @spec visitors(filter(), keyword()) :: [VisitorProfile.t()]
  def visitors(filter, opts \\ []) do
    filter
    |> base()
    |> order_by([p], desc: p.bot_score, desc: p.last_seen_at)
    |> limit(^Keyword.get(opts, :limit, @default_limit))
    |> repo().all()
  rescue
    error -> degrade("visitors", error, [])
  end

  @doc """
  The matching profiles grouped by `by`: for each group its `:key`, a
  `:label` (the network's name, the User-Agent; otherwise `nil`), how many
  `:visitors`, how many of them `:likely` bots, the highest score
  (`:top_score`) and when one was last seen. The groups with the most likely
  bots first. Profiles without the grouped value aren't in any group.
  """
  @spec groups(atom(), filter(), keyword()) :: [map()]
  def groups(by, filter, opts \\ []) when by in @groups do
    likely = BotScore.threshold(:likely)

    from(k in subquery(keyed(by, base(filter))),
      where: not is_nil(k.key),
      group_by: k.key,
      order_by: [
        desc: filter(count(), k.score >= ^likely),
        desc: count(),
        asc: k.key
      ],
      limit: ^Keyword.get(opts, :limit, @default_limit),
      select: %{
        key: k.key,
        label: max(k.label),
        visitors: count(),
        likely: filter(count(), k.score >= ^likely),
        top_score: max(k.score),
        last_seen_at: max(k.last_seen_at)
      }
    )
    |> repo().all()
  rescue
    error -> degrade("groups", error, [])
  end

  @doc """
  How many profiles match `filter` whatever their score, how many of those
  are likely bots, how many suspicious, and how many distinct devices.
  """
  @spec summary(filter()) :: %{
          visitors: non_neg_integer(),
          likely: non_neg_integer(),
          suspicious: non_neg_integer(),
          devices: non_neg_integer()
        }
  def summary(filter) do
    likely = BotScore.threshold(:likely)
    suspicious = BotScore.threshold(:suspicious)

    from(p in base(Map.put(filter, :level, :all)),
      select: %{
        visitors: count(),
        likely: filter(count(), p.bot_score >= ^likely),
        suspicious: filter(count(), p.bot_score >= ^suspicious and p.bot_score < ^likely),
        devices: count(p.device_hash, :distinct)
      }
    )
    |> repo().one()
  rescue
    error -> degrade("summary", error, %{visitors: 0, likely: 0, suspicious: 0, devices: 0})
  end

  @doc """
  The latest visit of each of `visitor_ids`: `%{visitor_id => session_id}`.
  A visitor whose events are gone isn't in the map.
  """
  @spec latest_sessions([String.t()]) :: %{String.t() => Ecto.UUID.t()}
  def latest_sessions([]), do: %{}

  def latest_sessions(visitor_ids) when is_list(visitor_ids) do
    from(e in Event,
      where: e.visitor_id in ^visitor_ids,
      # An API request belongs to no visit (Collector.insert_api/5).
      where: e.event_type != "api",
      distinct: e.visitor_id,
      order_by: [asc: e.visitor_id, desc: e.inserted_at],
      select: {e.visitor_id, e.session_id}
    )
    |> repo().all()
    |> Map.new()
  rescue
    error -> degrade("latest_sessions", error, %{})
  end

  # ── marking by hand ───────────────────────────────────────────────────────

  @doc """
  Marks the stored visits of `target` as a bot's, for `reason`, and rebuilds
  the daily rollups they were counted in.

  Every event of each visit gets `is_bot` and `metadata["bot"] = reason`, as
  the module's own rules write them, so every report leaves the visit out
  and the daily bot rollup counts it under `reason` (see `reason/1` for what
  a reason may be; the module's own rule names — `"no_js"`, `"rate"`,
  `"webdriver"`, `"prefetch"` — are refused, since the rules treat them in
  their own ways). A query target is widened to the whole visits it touches,
  as the rules flag whole visits. Only events no rule judged a bot's yet are
  marked (an event already a bot's keeps its reason), and API requests
  never, so running it twice changes nothing. The visitors' profiles get the reason too
  (`PhoenixKitWebAnalytics.BotScore`, weight 0: it names the verdict without
  moving the score), and a visit still going on keeps it: its later hits
  are stored flagged.

  Then every completed day it touched is rolled up again
  (`PhoenixKitWebAnalytics.Retention.rebuild_days/1`), all under the
  retention pass's lock. A day whose raw events are no longer whole (past
  the retention horizon, or pruned under a shorter one) keeps its rollup:
  its events are marked, its totals are not rebuilt, and it is listed under
  `skipped`. Today needs nothing: its reports read raw events. A day whose
  rebuild failed is listed under `failed`; running the same call again
  rebuilds every day of the target, so it repairs them. A query target is
  run once, as written (its order and limit included), and the visits of
  the rows it returns are marked.

  Options:

    * `:from`, `:to` — only events on or after / before this time (a
      `DateTime`, or a `Date` for the start of that UTC day)
    * `:note` — a few words for the activity log (500 characters at most)
    * `:dry_run` — `true` counts the events and days without changing
      anything
    * `:actor_uuid` — who did it, for the activity log
    * `:wait_ms` — how long to wait for a running retention pass (60 s)
    * `:timeout` — how long each stage of the call may take (an hour): a
      query target's own read, and the locked change after it

  Returns `{:ok, %{events: n, days: dates, rebuilt: dates, skipped: dates,
  failed: dates}}`, or `{:error, :invalid_reason}`,
  `{:error, :invalid_period}` (a bound that is no `DateTime` or `Date`),
  `{:error, :invalid_target}`, or `{:error, :busy}` when a retention pass
  held the lock all the while (nothing was changed). A query target the
  database refuses, or that runs past `:timeout`, raises its own error.
  """
  @spec mark(target(), String.t(), keyword()) ::
          {:ok, outcome()} | {:error, :invalid_reason | :invalid_period | :invalid_target | :busy}
  def mark(target, reason, opts \\ []) do
    with {:ok, reason} <- mark_reason(reason),
         :ok <- valid_period(opts),
         {:ok, query} <- target_query(target, opts) do
      run(
        opts,
        fn -> count_only(not_marked(query, reason)) end,
        fn -> mark_locked(query, reason, opts) end
      )
    end
  end

  # A dry run counts, on a connection of its own so that `:timeout` holds for
  # it too (the pool's default 15 s would cut a count over a large table);
  # otherwise the change runs under the retention lock.
  defp run(opts, dry_run, change) do
    if Keyword.get(opts, :dry_run, false),
      do: repo().checkout(dry_run, timeout: timeout(opts)),
      else: Retention.with_lock(change, opts)
  end

  defp timeout(opts), do: Keyword.get(opts, :timeout, :timer.hours(1))

  defp count_only(query),
    do:
      {:ok, %{events: repo().aggregate(query, :count), days: touched_days(query), dry_run: true}}

  defp mark_locked(query, reason, opts) do
    pending = not_marked(query, reason)
    # Every day of the target, not only those with events left to mark: a
    # run whose rebuild failed part way is repaired by running it again.
    days = touched_days(query)
    {rebuildable, skipped} = Retention.rebuildable_days(days)
    visitors = visitor_ids(pending)

    events = write_by_day(pending, touched_days(pending), mark_update(reason))
    Profiles.add_reason(visitors, reason)
    rebuilt = Retention.rebuild_days(rebuildable)

    log("bots.marked", opts, %{
      "reason" => reason,
      "events" => events,
      "days" => length(days),
      "note" => note(opts)
    })

    {:ok, Map.merge(%{events: events, days: days, skipped: skipped}, rebuilt)}
  end

  @doc """
  Takes back what `mark/3` did for `reason` on the visits of `target`:
  their events are no longer a bot's (unless a declared bot's User-Agent
  says so), the profiles lose the reason, and the days are rolled up again
  the same way. Only marks made by hand are lifted, never a rule's verdict.
  Takes the same options and returns the same shape as `mark/3`.
  """
  @spec unmark(target(), String.t(), keyword()) ::
          {:ok, outcome()} | {:error, :invalid_reason | :invalid_period | :invalid_target | :busy}
  def unmark(target, reason, opts \\ []) do
    with {:ok, reason} <- mark_reason(reason),
         :ok <- valid_period(opts),
         {:ok, query} <- target_query(target, opts) do
      marked =
        query
        |> where([e], fragment("?->>'bot' = ?::text", e.metadata, ^reason))
        |> where([e], fragment("?->>'bot_manual' = 'true'", e.metadata))

      run(
        opts,
        fn -> count_only(marked) end,
        fn -> unmark_locked(query, marked, reason, opts) end
      )
    end
  end

  defp unmark_locked(query, marked, reason, opts) do
    # Every day of the target, as in `mark_locked/3`: running it again
    # repairs a day whose rebuild failed.
    days = touched_days(query)
    {rebuildable, skipped} = Retention.rebuildable_days(days)
    visitors = visitor_ids(marked)

    events = write_by_day(marked, touched_days(marked), unmark_update())
    # A visitor with another visit still marked for it keeps the reason.
    Profiles.remove_reason(visitors -- visitor_ids(still_marked(visitors, reason)), reason)
    rebuilt = Retention.rebuild_days(rebuildable)

    log("bots.unmarked", opts, %{
      "reason" => reason,
      "events" => events,
      "days" => length(days),
      "note" => note(opts)
    })

    {:ok, Map.merge(%{events: events, days: days, skipped: skipped}, rebuilt)}
  end

  @doc """
  Runs the no-JavaScript judgement (`PhoenixKitWebAnalytics.BotSignals`)
  over the visits that started between `from` and `to`, and rebuilds the
  daily rollups of the days it flagged visits on — under the retention
  pass's lock, with the same care for days whose raw events aren't whole as
  `mark/3`.

  The hourly pass judges only the last couple of hours, and none of the
  visits from before the node started; this is for a rule switched on after
  the fact, or a gap. See `BotSignals.judge_period/3` for what it refuses.
  Options: `:dry_run`, `:note`, `:actor_uuid`, `:wait_ms`, `:timeout`, as in
  `mark/3`.

  Returns `{:ok, %{visits: n, days: dates, rebuilt: …, skipped: …,
  failed: …}}` (on a dry run only the visits are counted, `days` is empty),
  `{:error, :invalid_period}` when `to` is before `from`, `{:error, :busy}`
  as in `mark/3`, or the error `judge_period/3` gave.
  """
  @spec judge_no_js(DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, outcome()} | {:error, atom()}
  def judge_no_js(%DateTime{} = from, %DateTime{} = to, opts \\ []) do
    if DateTime.compare(from, to) == :gt,
      do: {:error, :invalid_period},
      else: run(opts, fn -> judge_count(from, to) end, fn -> judge_locked(from, to, opts) end)
  end

  defp judge_count(from, to) do
    with {:ok, visits} <- BotSignals.judge_period(from, to, dry_run: true),
         do: {:ok, %{visits: visits, days: [], dry_run: true}}
  end

  defp judge_locked(from, to, opts) do
    # Asked before anything changes: afterwards the raw totals of a day this
    # run flagged visits on are below its rollup's by design. A visit that
    # started in the window can run into the next day.
    candidates =
      Date.range(DateTime.to_date(from), Date.add(DateTime.to_date(to), 1)) |> Enum.to_list()

    {rebuildable, kept} = Retention.rebuildable_days(candidates)

    with {:ok, visits} <- BotSignals.judge_period(from, to) do
      # Every day with a no_js verdict in reach: one this run flagged can't
      # be told from one an earlier pass did without keeping the IDs, and
      # rolling up an unchanged day again changes nothing. Asked even when
      # this run flagged none, so running it again repairs a failed rebuild.
      days = no_js_days(from, to)
      rebuilt = Retention.rebuild_days(Enum.filter(days, &(&1 in rebuildable)))

      log("bots.no_js_judged", opts, %{
        "from" => DateTime.to_iso8601(from),
        "to" => DateTime.to_iso8601(to),
        "visits" => visits,
        "days" => length(days),
        "note" => note(opts)
      })

      # Kept: a day whose raw events aren't whole, or one past the days
      # asked about (a visit that ran on), which wasn't checked in time.
      skipped = Enum.filter(days, &(&1 in kept or &1 not in candidates))
      {:ok, Map.merge(%{visits: visits, days: days, skipped: skipped}, rebuilt)}
    end
  end

  # Neither a rule's name nor a bot-score reason (on the profile it would
  # move the score by that reason's weight).
  defp mark_reason(reason) do
    cleaned = reason(reason)

    if is_nil(cleaned) or cleaned in @rule_reasons or BotScore.weight(cleaned) > 0,
      do: {:error, :invalid_reason},
      else: {:ok, cleaned}
  end

  defp target_query(ids, opts) when is_list(ids), do: target_query({:visitors, ids}, opts)

  defp target_query({:visitors, ids}, opts) when is_list(ids) do
    if Enum.all?(ids, &is_binary/1),
      do: {:ok, bounded(from(e in Event, where: e.visitor_id in ^ids), opts)},
      else: {:error, :invalid_target}
  end

  defp target_query({:sessions, ids}, opts) when is_list(ids) do
    case cast_uuids(ids) do
      {:ok, uuids} -> {:ok, bounded(from(e in Event, where: e.session_id in ^uuids), opts)}
      :error -> {:error, :invalid_target}
    end
  end

  # Any query over the events, run once as the caller wrote it (its order
  # and limit included): the visits of the rows it names. Read once, so
  # marking part of a visit can't change what the query names half way.
  defp target_query(queryable, opts)
       when is_atom(queryable) or is_struct(queryable, Ecto.Query) do
    # Only building it is "not a target": a query that fails or times out in
    # the database raises, so the caller sees why.
    with {:ok, picked} <- picked_sessions(queryable, opts) do
      sessions = picked |> repo().all(timeout: timeout(opts)) |> Enum.uniq()
      {:ok, bounded(from(e in Event, where: e.session_id in ^sessions), opts)}
    end
  end

  defp target_query(_target, _opts), do: {:error, :invalid_target}

  defp picked_sessions(queryable, opts) do
    picked = queryable |> Ecto.Queryable.to_query() |> exclude(:select)

    if elem(picked.from.source, 1) == Event,
      do: {:ok, picked |> bounded(opts) |> select([q], q.session_id)},
      else: {:error, :invalid_target}
  rescue
    _ -> {:error, :invalid_target}
  end

  defp visitor_ids(query),
    do: query |> exclude(:select) |> select([e], e.visitor_id) |> distinct(true) |> repo().all()

  defp still_marked(visitors, reason) do
    from(e in Event,
      where: e.visitor_id in ^visitors,
      where: fragment("?->>'bot' = ?::text", e.metadata, ^reason),
      where: fragment("?->>'bot_manual' = 'true'", e.metadata)
    )
  end

  defp cast_uuids(ids) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case Ecto.UUID.cast(id) do
        {:ok, uuid} -> {:cont, {:ok, [uuid | acc]}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp bounded(query, opts) do
    query
    |> bound(:from, start_of(opts[:from]))
    |> bound(:to, start_of(opts[:to]))
  end

  defp bound(query, _side, nil), do: query
  defp bound(query, :from, at), do: where(query, [e], e.inserted_at >= ^at)
  defp bound(query, :to, at), do: where(query, [e], e.inserted_at < ^at)

  # A bound that isn't a time would otherwise be no bound at all.
  defp valid_period(opts) do
    if Enum.all?([:from, :to], &(is_nil(opts[&1]) or not is_nil(start_of(opts[&1])))),
      do: :ok,
      else: {:error, :invalid_period}
  end

  defp start_of(%DateTime{} = at), do: at
  defp start_of(%Date{} = date), do: DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
  defp start_of(_value), do: nil

  # A row a rule already judged keeps its verdict (and `unmark/3` can then
  # never take one away); an API request is no visit's.
  defp not_marked(query, _reason),
    do: where(query, [e], not e.is_bot and e.event_type != "api")

  # Stored times are UTC, so the cast is the UTC day.
  defp touched_days(query) do
    from(e in exclude(query, :select), distinct: true, select: fragment("?::date", e.inserted_at))
    |> repo().all()
    |> Enum.sort(Date)
  end

  # `bot_manual` tells a mark made here from a rule's verdict: the collector
  # passes it on to the visit's later hits, and only it can be unmarked.
  defp mark_update(reason) do
    [
      is_bot: true,
      metadata:
        dynamic(
          [e],
          fragment(
            "COALESCE(?, '{}'::jsonb) || jsonb_build_object('bot', ?::text, 'bot_manual', true)",
            e.metadata,
            ^reason
          )
        )
    ]
  end

  # A declared bot (its User-Agent says so) stays a bot.
  defp unmark_update do
    [
      is_bot: dynamic([e], fragment("? IS NOT DISTINCT FROM 'bot'", e.device_type)),
      metadata: dynamic([e], fragment("? - 'bot' - 'bot_manual'", e.metadata))
    ]
  end

  # One statement per day, so a scraper's months of rows are never one
  # update that runs into a statement timeout.
  defp write_by_day(query, days, set) do
    Enum.reduce(days, 0, fn day, total ->
      from = DateTime.new!(day, ~T[00:00:00], "Etc/UTC")
      to = DateTime.new!(Date.add(day, 1), ~T[00:00:00], "Etc/UTC")

      {count, _} =
        query
        |> exclude(:select)
        |> where([e], e.inserted_at >= ^from and e.inserted_at < ^to)
        |> update(set: ^set)
        |> repo().update_all([])

      total + count
    end)
  end

  # The days of the visits that started in the window with a no_js verdict
  # — however long they ran past its end.
  defp no_js_days(from, to) do
    starts =
      from(s in Event,
        where: s.session_start and s.inserted_at >= ^from and s.inserted_at < ^to,
        where: s.is_bot and fragment("?->>'bot' = 'no_js'", s.metadata),
        select: s.session_id
      )

    from(e in Event, where: e.session_id in subquery(starts))
    |> touched_days()
  end

  defp note(opts) do
    case opts[:note] do
      note when is_binary(note) -> String.slice(note, 0, @max_note)
      _ -> nil
    end
  end

  defp log(action, opts, metadata) do
    PhoenixKit.Activity.log(@module_key, action,
      actor_uuid: Keyword.get(opts, :actor_uuid),
      resource_type: "web_analytics_bots",
      metadata: metadata
    )
  rescue
    error ->
      Logger.warning(
        "[WebAnalytics] activity log failed for #{action}: #{Exception.message(error)}"
      )
  end

  @doc """
  A bot reason as it is stored and counted: trimmed and lowercased, 1–20
  characters of `a-z`, `0-9`, `_` and `-`, starting with a letter or a
  digit. `nil` for anything else, and for `"user_agent"` and `"other"`,
  which the daily bot rollup keeps for bots that say so in their User-Agent
  and for reasons that don't pass.

      iex> PhoenixKitWebAnalytics.Bots.reason(" Scraper ")
      "scraper"

      iex> PhoenixKitWebAnalytics.Bots.reason("a scraper!")
      nil
  """
  @spec reason(term()) :: String.t() | nil
  def reason(value) when is_binary(value) do
    cleaned = value |> String.trim() |> String.downcase()

    if Regex.match?(@reason_regex, cleaned) and cleaned not in @reserved_reasons,
      do: cleaned,
      else: nil
  end

  def reason(_value), do: nil

  @doc false
  # For the rollup's SQL, which applies `reason/1`'s rule to stored rows.
  @spec reason_pattern() :: String.t()
  def reason_pattern, do: @reason_pattern

  @doc false
  @spec reserved_reasons() :: [String.t()]
  def reserved_reasons, do: @reserved_reasons

  @doc "The MD5 a User-Agent is grouped and filtered by."
  @spec agent_key(String.t()) :: String.t()
  def agent_key(user_agent) when is_binary(user_agent),
    do: :crypto.hash(:md5, user_agent) |> Base.encode16(case: :lower)

  # ── internals ─────────────────────────────────────────────────────────────

  # An address's subnet: the /24 of an IPv4 one, the /48 of an IPv6 one. A
  # stored network ("203.0.113.0/24") is its own.
  defmacrop subnet(ip) do
    quote do
      fragment(
        "network(set_masklen(?::inet, CASE WHEN family(?::inet) = 4 THEN 24 ELSE 48 END))::text",
        unquote(ip),
        unquote(ip)
      )
    end
  end

  defp base(filter) do
    VisitorProfile
    |> since(filter[:days])
    |> floor(filter[:level])
    |> narrow(:asn, filter[:asn])
    |> narrow(:subnet, filter[:subnet])
    |> narrow(:ip, filter[:ip])
    |> narrow(:device, filter[:device])
    |> narrow(:agent, filter[:agent])
  end

  defp since(query, days) when is_integer(days) and days > 0 do
    cutoff = DateTime.add(DateTime.utc_now(), -days * 86_400, :second)
    where(query, [p], p.last_seen_at >= ^cutoff)
  end

  defp since(query, _days), do: query

  defp floor(query, level) when level in [:suspicious, :likely] do
    threshold = BotScore.threshold(level)
    where(query, [p], p.bot_score >= ^threshold)
  end

  defp floor(query, _level), do: query

  defp narrow(query, _field, nil), do: query
  defp narrow(query, :asn, asn) when is_integer(asn), do: where(query, [p], p.asn == ^asn)

  defp narrow(query, :subnet, subnet) when is_binary(subnet),
    do: where(query, [p], not is_nil(p.ip) and subnet(p.ip) == ^subnet)

  defp narrow(query, :ip, ip) when is_binary(ip), do: where(query, [p], p.ip == ^ip)

  defp narrow(query, :device, hash) when is_binary(hash),
    do: where(query, [p], p.device_hash == ^hash)

  defp narrow(query, :agent, md5) when is_binary(md5),
    do: where(query, [p], fragment("md5(?)", p.user_agent) == ^md5)

  defp narrow(query, _field, _value), do: query

  defp keyed(:network, query) do
    from(p in query,
      select: %{
        key: type(p.asn, :string),
        label: p.network,
        score: p.bot_score,
        last_seen_at: p.last_seen_at
      }
    )
  end

  defp keyed(:subnet, query) do
    from(p in query,
      where: not is_nil(p.ip),
      select: %{
        key: subnet(p.ip),
        label: type(^nil, :string),
        score: p.bot_score,
        last_seen_at: p.last_seen_at
      }
    )
  end

  defp keyed(:ip, query) do
    from(p in query,
      select: %{
        key: p.ip,
        label: type(^nil, :string),
        score: p.bot_score,
        last_seen_at: p.last_seen_at
      }
    )
  end

  defp keyed(:device, query) do
    from(p in query,
      select: %{
        key: p.device_hash,
        label: type(^nil, :string),
        score: p.bot_score,
        last_seen_at: p.last_seen_at
      }
    )
  end

  defp keyed(:agent, query) do
    from(p in query,
      select: %{
        key: fragment("md5(?)", p.user_agent),
        label: p.user_agent,
        score: p.bot_score,
        last_seen_at: p.last_seen_at
      }
    )
  end

  defp degrade(what, error, fallback) do
    Logger.warning("[WebAnalytics] bots #{what} failed: #{Exception.message(error)}")
    fallback
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
