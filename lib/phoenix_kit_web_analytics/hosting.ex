defmodule PhoenixKitWebAnalytics.Hosting do
  @moduledoc """
  Whether a visitor's network belongs to a hosting provider — a datacentre,
  a cloud, a VPN or proxy service — where few people browse from and bot
  farms run real browsers from.

  Most IP databases give only the network's number (ASN), so the host names
  the hosting networks it cares about, by number — and may let the geo
  resolver's own word count (`PhoenixKitWebAnalytics.Geo`'s `hosting: true`):

      config :phoenix_kit_web_analytics,
        # Networks by ASN, as integers (or "AS…" strings).
        hosting_asns: [14061, 9009, 60068],
        # Or a function asked for every ASN not in the list: {module, name},
        # called with the integer ASN, true for a hosting network.
        hosting_asn?: {MyApp.Networks, :hosting?},
        # And the resolver's `hosting: true` (off by default: a resolver that
        # already returned it only fed the bot score before).
        hosting_from_resolver: true

  No list ships with the module: which networks people browse from changes,
  a VPN provider's addresses are people's, and a shipped list would go stale
  silently. The answer is used twice:

    * every hit from such a network carries the `datacenter` bit of
      `PhoenixKitWebAnalytics.TrafficFlags`, so the statistics leave it out
      while `web_analytics_exclude_datacenter` is on (the default), and the
      reports can show it on its own. Nothing is blocked and nobody is called
      a bot: a person on a VPN is counted apart, not dropped;
    * the visitor's profile gets `hosting`, which the bot score weighs
      (`PhoenixKitWebAnalytics.BotScore`'s `hosting_network`), when
      `web_analytics_store_network` keeps the network.

  The ASN comes from the hit (`network:`, see
  `PhoenixKitWebAnalytics.Collector`) or the resolver, asked once per hit,
  off the request — with an edge-provided country (Cloudflare and the like)
  it is asked for the network only when something here needs it.
  """

  require Logger

  @doc """
  Whether `network` (`%{asn: _, hosting: _}`, as a resolver returns it) is a
  hosting provider's: the host's list or function names its ASN, or — with
  `hosting_from_resolver: true` — the resolver said so. `false` when nothing
  says so.
  """
  @spec hosting?(map() | nil) :: boolean()
  def hosting?(%{} = network) do
    (network[:hosting] == true and from_resolver?()) or listed?(asn(network[:asn]))
  end

  def hosting?(_network), do: false

  @doc """
  Whether the host asked for hosting networks to be told at all
  (`hosting_asns`, `hosting_asn?`, `hosting_from_resolver`) — when it
  hasn't, nothing is, and an edge-provided location needs no lookup for the
  network.
  """
  @spec configured?() :: boolean()
  def configured? do
    configured_asns() != [] or from_resolver?() or
      match?({m, f} when is_atom(m) and is_atom(f), callback())
  end

  @doc """
  An ASN as an integer, from an integer or a string such as `"AS13335"`;
  `nil` for anything else.

      iex> PhoenixKitWebAnalytics.Hosting.asn("AS13335")
      13335

      iex> PhoenixKitWebAnalytics.Hosting.asn("cloud")
      nil
  """
  @spec asn(term()) :: pos_integer() | nil
  def asn(value) when is_integer(value) and value > 0, do: value

  def asn(value) when is_binary(value) do
    case value
         |> String.trim()
         |> String.upcase()
         |> String.trim_leading("AS")
         |> Integer.parse() do
      {number, ""} when number > 0 -> number
      _ -> nil
    end
  end

  def asn(_value), do: nil

  # ── internals ─────────────────────────────────────────────────────────────

  defp listed?(nil), do: false

  defp listed?(asn) do
    Enum.any?(configured_asns(), &(asn(&1) == asn)) or asked?(asn)
  end

  defp configured_asns do
    case Application.get_env(:phoenix_kit_web_analytics, :hosting_asns, []) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp callback, do: Application.get_env(:phoenix_kit_web_analytics, :hosting_asn?)

  defp from_resolver?,
    do: Application.get_env(:phoenix_kit_web_analytics, :hosting_from_resolver, false) == true

  # The host's function must never cost the hit: anything but `true` — an
  # error, a throw, an exit — is "not a hosting network".
  defp asked?(asn) do
    case callback() do
      {module, function} when is_atom(module) and is_atom(function) ->
        apply(module, function, [asn]) == true

      _ ->
        false
    end
  rescue
    error ->
      Logger.debug("[WebAnalytics] hosting_asn? failed: #{Exception.message(error)}")
      false
  catch
    _kind, _reason -> false
  end
end
