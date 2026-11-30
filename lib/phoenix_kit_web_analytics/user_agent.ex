defmodule PhoenixKitWebAnalytics.UserAgent do
  @moduledoc """
  A deliberately small User-Agent classifier: browser, OS, device class, and
  "does this look automated".

  ## Why not a UA-parsing library

  Full parsers ship a regex database of thousands of entries and refresh it on
  a release cadence. This module recognises the families that actually show up
  in aggregate reports and labels everything else `"Other"` — which is the
  honest answer for a long tail that would otherwise be a hundred one-row
  entries in the browsers table. No dependency, no database to keep current,
  and the parse is a handful of regex matches on a string we already have.

  ## What it deliberately does not do

  This is classification, not fingerprinting. Nothing here is combined with
  anything else to make a durable identifier: `visitor_id` is built from a
  daily-rotating salted hash (see `PhoenixKitWebAnalytics.Visitor`), and the
  raw User-Agent string is never stored.

      iex> PhoenixKitWebAnalytics.UserAgent.parse("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36").browser
      "Chrome"

      iex> PhoenixKitWebAnalytics.UserAgent.parse("Googlebot/2.1 (+http://www.google.com/bot.html)").bot?
      true
  """

  @type t :: %{
          browser: String.t(),
          browser_version: String.t() | nil,
          os: String.t(),
          os_version: String.t() | nil,
          device_type: String.t(),
          bot?: boolean()
        }

  # Ordered: the first match wins, so more specific families come first.
  # Edge/Opera/Samsung all claim "Chrome", and Chrome claims "Safari".
  # Functions, not module attributes: on OTP 28 a compiled regex carries a
  # reference, and a regex nested inside a list attribute cannot be escaped
  # into a function body ("cannot inject attribute @browsers ... cannot escape
  # #Reference"). A bare regex attribute is rewritten by the compiler, a list of
  # them is not, so the lists live in functions and compile at runtime.
  defp browsers,
    do: [
      {"Edge", ~r{Edge?[/ ](\d+[\d.]*)}},
      {"Opera", ~r{(?:OPR|Opera)[/ ](\d+[\d.]*)}},
      {"Vivaldi", ~r{Vivaldi/(\d+[\d.]*)}},
      {"Brave", ~r{Brave/(\d+[\d.]*)}},
      {"Samsung Internet", ~r{SamsungBrowser/(\d+[\d.]*)}},
      {"Yandex Browser", ~r{YaBrowser/(\d+[\d.]*)}},
      {"Firefox", ~r{(?:Firefox|FxiOS)/(\d+[\d.]*)}},
      {"Chrome", ~r{(?:Chrome|CriOS|Chromium)/(\d+[\d.]*)}},
      {"Safari", ~r{Version/(\d+[\d.]*).*Safari}},
      {"Internet Explorer", ~r{(?:MSIE |rv:)(\d+[\d.]*).*Trident}}
    ]

  defp operating_systems,
    do: [
      {"Windows", ~r{Windows NT (\d+[\d.]*)}},
      {"Android", ~r{Android (\d+[\d.]*)}},
      {"iOS", ~r{(?:iPhone|iPad|iPod).*OS (\d+[\d_]*)}},
      {"macOS", ~r{Mac OS X (\d+[\d_.]*)}},
      {"Chrome OS", ~r{CrOS \S+ (\d+[\d.]*)}},
      {"Ubuntu", ~r{Ubuntu}},
      {"Linux", ~r{Linux}},
      {"FreeBSD", ~r{FreeBSD}}
    ]

  # Substring markers (already downcased) rather than one giant regex: cheaper,
  # and easier to extend without re-reasoning about alternation order.
  # k6 is only its own token at the start ("k6/0.54.0 (https://k6.io/)"): as a
  # substring it would match a phone model.
  @bot_markers ~w(
    bot crawl spider slurp scrap fetcher curl wget python-requests go-http-client
    java/ okhttp libwww-perl httpclient axios node-fetch headless phantomjs
    lighthouse pagespeed gtmetrix pingdom uptime monitor statuscake
    facebookexternalhit whatsapp telegrambot twitterbot linkedinbot slackbot
    discordbot embedly quora preview feedly rss-parser semrush ahrefs mj12
    dotbot dataprovider zgrab masscan censys expanse
    googleother google-inspectiontool google-extended mediapartners-google
    apis-google heritrix rootevidence playwright puppeteer selenium
  )

  @unknown %{
    browser: "Unknown",
    browser_version: nil,
    os: "Unknown",
    os_version: nil,
    device_type: "unknown",
    bot?: false
  }

  @doc """
  Parses a User-Agent header.

  An empty or missing header yields all-`"Unknown"` with `bot?: false` — a
  client that sends no UA is unusual but not necessarily automated, and
  guessing "bot" there would silently drop real traffic.
  """
  @spec parse(String.t() | nil) :: t()
  def parse(nil), do: @unknown
  def parse(""), do: @unknown

  def parse(user_agent) when is_binary(user_agent) do
    downcased = String.downcase(user_agent)

    if bot?(downcased) do
      %{@unknown | browser: "Bot", os: "Bot", device_type: "bot", bot?: true}
    else
      {browser, browser_version} = match_first(browsers(), user_agent)
      {os, os_version} = match_first(operating_systems(), user_agent)

      %{
        browser: browser,
        browser_version: browser_version,
        os: os,
        os_version: normalize_os_version(os_version),
        device_type: device_type(user_agent, downcased),
        bot?: false
      }
    end
  end

  def parse(_user_agent), do: @unknown

  @doc """
  Whether the User-Agent looks automated.

  Accepts the raw header; matching is case-insensitive.
  """
  @spec bot?(String.t() | nil) :: boolean()
  def bot?(user_agent), do: bot_marker(user_agent) != nil

  @doc """
  Which rule calls the User-Agent automated, or `nil` when none does: the
  matched marker (`"bot"`, `"headless"`, `"curl"` …), `"k6/"`, or `"bare"`
  for a header that is only `Mozilla/5.0`. Used to explain a dropped hit in
  the debug log; never stored.

      iex> PhoenixKitWebAnalytics.UserAgent.bot_marker("Mozilla/5.0 (X11; Linux x86_64) HeadlessChrome/120.0")
      "headless"
  """
  @spec bot_marker(String.t() | nil) :: String.t() | nil
  def bot_marker(user_agent) when is_binary(user_agent) do
    downcased = user_agent |> String.trim() |> String.downcase()

    cond do
      marker = Enum.find(@bot_markers, &String.contains?(downcased, &1)) -> marker
      String.starts_with?(downcased, "k6/") -> "k6/"
      bare?(downcased) -> "bare"
      true -> nil
    end
  end

  def bot_marker(_user_agent), do: nil

  @products ~w(Googlebot Googlebot-Image Googlebot-Video Googlebot-News GPTBot ChatGPT-User
    OAI-SearchBot ClaudeBot AhrefsBot bingbot DuckDuckBot DuckDuckBot-Https YandexBot
    Baiduspider Applebot PetalBot Bytespider MJ12bot Mail.RU_Bot 360Spider SemrushBot
    Amazonbot CCBot PerplexityBot meta-externalagent HeadlessChrome Java)
  @known_products Map.new(@products, &{String.downcase(&1), &1})
  @product_names Map.new(@bot_markers ++ @products, &{String.downcase(&1), &1})
  @bot_labels Enum.uniq(["bare", "k6" | @bot_markers ++ Map.values(@product_names)])
  @doc false
  def bot_labels, do: @bot_labels

  @doc """
  Returns a canonical product name for a recognized bot, or the classifier's
  marker for other automated User-Agents. Every label is a fixed string.

      iex> PhoenixKitWebAnalytics.UserAgent.bot_name("Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)")
      "Googlebot"

      iex> PhoenixKitWebAnalytics.UserAgent.bot_name("curl/8.4.0")
      "curl"
  """
  @spec bot_name(String.t() | nil) :: String.t() | nil
  def bot_name(user_agent) when is_binary(user_agent) do
    case bot_marker(user_agent) do
      nil -> nil
      "k6/" -> "k6"
      "bare" -> "bare"
      marker -> named_token(user_agent, marker) || marker
    end
  end

  def bot_name(_user_agent), do: nil

  # ── internals ─────────────────────────────────────────────────────────────

  # A known product anywhere in the header names the bot first: the marker
  # that matched can sit in another token (ChatGPT-User's "bot" is only in
  # its `+https://openai.com/bot` URL). Otherwise the token carrying the
  # marker names it, when it is a product or a marker itself.
  defp named_token(user_agent, marker) do
    tokens =
      user_agent
      |> String.downcase()
      |> String.split(~r/[\s;()]+/, trim: true)
      |> Enum.map(&{&1, &1 |> String.split("/", parts: 2) |> hd()})

    Enum.find_value(tokens, fn {_token, product} -> Map.get(@known_products, product) end) ||
      Enum.find_value(tokens, fn {token, product} ->
        if String.contains?(token, marker), do: Map.get(@product_names, product)
      end)
  end

  # A User-Agent that is only the product token — "Mozilla/5.0", no platform
  # in brackets — is a script's default, never a browser's. A binary match,
  # not a regex: OTP 28 can't keep a compiled regex in an attribute, and a
  # literal in the function is rebuilt on every call.
  defp bare?("mozilla/" <> version), do: bare_version?(version)
  defp bare?(_downcased), do: false

  # `5` or `5.0`: digits, then optionally a dot and more digits.
  defp bare_version?(version) do
    case digits(version, 0) do
      {major, ""} when major > 0 -> true
      {major, "." <> minor} when major > 0 -> match?({n, ""} when n > 0, digits(minor, 0))
      _ -> false
    end
  end

  # How many ASCII digits `binary` starts with, and what follows them.
  defp digits(<<char, rest::binary>>, count) when char in ?0..?9, do: digits(rest, count + 1)
  defp digits(rest, count), do: {count, rest}

  defp match_first(patterns, user_agent) do
    Enum.find_value(patterns, {"Other", nil}, fn {name, regex} ->
      case Regex.run(regex, user_agent) do
        [_full, version | _] -> {name, version}
        [_full] -> {name, nil}
        nil -> nil
      end
    end)
  end

  # Apple reports "10_15_7"; report it the way people write it.
  defp normalize_os_version(nil), do: nil
  defp normalize_os_version(version), do: String.replace(version, "_", ".")

  defp device_type(user_agent, downcased) do
    cond do
      String.contains?(user_agent, "iPad") -> "tablet"
      String.contains?(downcased, "tablet") -> "tablet"
      android_tablet?(user_agent) -> "tablet"
      String.contains?(downcased, "mobi") -> "mobile"
      String.contains?(user_agent, "iPhone") -> "mobile"
      String.contains?(user_agent, "iPod") -> "mobile"
      true -> "desktop"
    end
  end

  # Android phones carry "Mobile" in the token list; Android tablets omit it.
  defp android_tablet?(user_agent) do
    String.contains?(user_agent, "Android") and not String.contains?(user_agent, "Mobile")
  end
end
