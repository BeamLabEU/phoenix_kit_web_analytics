defmodule PhoenixKitWebAnalytics.UserAgentTest do
  use ExUnit.Case, async: true

  alias PhoenixKitWebAnalytics.UserAgent

  @chrome "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
  @safari_mac "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.2 Safari/605.1.15"
  @iphone "Mozilla/5.0 (iPhone; CPU iPhone OS 17_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.2 Mobile/15E148 Safari/604.1"
  @ipad "Mozilla/5.0 (iPad; CPU OS 17_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.2 Safari/604.1"
  @android_phone "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36"
  @android_tablet "Mozilla/5.0 (Linux; Android 13; SM-X700) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
  @firefox "Mozilla/5.0 (X11; Linux x86_64; rv:121.0) Gecko/20100101 Firefox/121.0"
  @edge "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36 Edg/120.0.0.0"

  describe "browser detection" do
    test "Chrome on Windows" do
      parsed = UserAgent.parse(@chrome)

      assert parsed.browser == "Chrome"
      assert parsed.browser_version == "120.0.0.0"
      assert parsed.os == "Windows"
      assert parsed.device_type == "desktop"
      refute parsed.bot?
    end

    test "Safari is not reported as Chrome" do
      assert UserAgent.parse(@safari_mac).browser == "Safari"
    end

    test "Firefox" do
      parsed = UserAgent.parse(@firefox)

      assert parsed.browser == "Firefox"
      assert parsed.browser_version == "121.0"
      assert parsed.os == "Linux"
    end

    test "Edge wins over the Chrome token it also carries" do
      assert UserAgent.parse(@edge).browser == "Edge"
    end
  end

  describe "operating systems" do
    test "macOS version underscores are normalized to dots" do
      parsed = UserAgent.parse(@safari_mac)

      assert parsed.os == "macOS"
      assert parsed.os_version == "10.15.7"
    end

    test "iOS" do
      parsed = UserAgent.parse(@iphone)

      assert parsed.os == "iOS"
      assert parsed.os_version == "17.2"
    end

    test "Android" do
      assert UserAgent.parse(@android_phone).os == "Android"
    end
  end

  describe "device classification" do
    test "iPhone is mobile, iPad is tablet" do
      assert UserAgent.parse(@iphone).device_type == "mobile"
      assert UserAgent.parse(@ipad).device_type == "tablet"
    end

    test "Android with the Mobile token is a phone, without it a tablet" do
      assert UserAgent.parse(@android_phone).device_type == "mobile"
      assert UserAgent.parse(@android_tablet).device_type == "tablet"
    end
  end

  describe "bot detection" do
    test "recognises crawlers, tools, and monitors" do
      bots = [
        "Googlebot/2.1 (+http://www.google.com/bot.html)",
        "Mozilla/5.0 (compatible; bingbot/2.0; +http://www.bing.com/bingbot.htm)",
        "curl/8.4.0",
        "python-requests/2.31.0",
        "Mozilla/5.0 (compatible; AhrefsBot/7.0)",
        "facebookexternalhit/1.1",
        "Mozilla/5.0 (X11; Linux x86_64) HeadlessChrome/120.0.0.0",
        "Mozilla/5.0 (Linux; Android 6.0.1; Nexus 5X Build/MMB29P) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/153.0.8010.52 Mobile Safari/537.36 (compatible; GoogleOther)",
        "Mozilla/5.0 (compatible; heritrix/3.4.0 +https://example.com)",
        "RootEvidence/1.0",
        "k6/0.54.0 (https://k6.io/)",
        "Mozilla/5.0 (compatible; Google-InspectionTool/1.0)",
        "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Playwright/1.48 Safari/537.36",
        "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Puppeteer/23.0 Safari/537.36",
        "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Selenium/4.25 Safari/537.36",
        "Mozilla/5.0",
        " mozilla/4.0 "
      ]

      for ua <- bots do
        assert UserAgent.bot?(ua), "expected #{ua} to be detected as a bot"
        assert UserAgent.parse(ua).device_type == "bot"
      end
    end

    test "a bare product token is a script's, a platform in brackets is a browser's" do
      for ua <- ["Mozilla/5.0", "mozilla/5", "MOZILLA/4.01", "Mozilla/50.00", "  Mozilla/5.0\n"] do
        assert UserAgent.bot?(ua), "expected #{inspect(ua)} to be detected as a bot"
      end

      for ua <- [
            "Mozilla/",
            "Mozilla/5.",
            "Mozilla/.5",
            "Mozilla/5.0.1",
            "Mozilla/5..0",
            "Mozilla/5.0x",
            "Mozilla/five",
            "Mozilla/٥.٠",
            "Mozilla/5.0 (X11; Linux x86_64)",
            "Mozilla/5.0;",
            "Mozilla 5.0",
            "xMozilla/5.0",
            "Opera/9.80"
          ] do
        refute UserAgent.bot?(ua), "expected #{inspect(ua)} not to be detected as a bot"
      end
    end

    test "the bare token is read as the old pattern read it" do
      old = ~r{^mozilla/\d+(\.\d+)?$}

      for ua <- [
            "mozilla/5.0",
            "mozilla/5",
            "mozilla/0.0",
            "mozilla/007",
            "mozilla/5.",
            "mozilla/.5",
            "mozilla/5.0.0",
            "mozilla/5.0 ",
            "mozilla/5.0a",
            "mozilla/",
            "mozilla"
          ] do
        expected = Regex.match?(old, String.downcase(String.trim(ua)))
        assert UserAgent.bot?(ua) == expected, inspect(ua)
      end
    end

    test "k6 is the token a load test starts with, not a phone model inside brackets" do
      assert UserAgent.bot?("k6/0.54.0 (https://k6.io/)")
      assert UserAgent.bot?("  K6/1.0")
      refute UserAgent.bot?("Mozilla/5.0 (Linux; Android 10; K6/Note) AppleWebKit/537.36")
      refute UserAgent.bot?("Mozilla/5.0 (Linux; Android 10; K6) Chrome/120.0.0.0 Mobile")
    end

    test "real browsers are not flagged" do
      for ua <- [@chrome, @safari_mac, @iphone, @firefox, @edge, @android_phone] do
        refute UserAgent.bot?(ua), "expected #{ua} not to be detected as a bot"
      end
    end
  end

  describe "degenerate input" do
    test "nil, empty, and unparseable strings never raise" do
      for ua <- [nil, "", "???", 12_345, %{}] do
        parsed = UserAgent.parse(ua)

        # Nothing to go on is "Unknown"; something unrecognisable is "Other".
        assert parsed.browser == if(ua == "???", do: "Other", else: "Unknown")
        refute parsed.bot?
      end
    end

    test "a missing User-Agent is not assumed to be a bot" do
      refute UserAgent.parse(nil).bot?
      refute UserAgent.bot?(nil)
    end
  end

  describe "bot_marker/1" do
    test "names the rule that matched" do
      assert UserAgent.bot_marker("Googlebot/2.1 (+http://www.google.com/bot.html)") == "bot"
      assert UserAgent.bot_marker("curl/8.4.0") == "curl"
      assert UserAgent.bot_marker("k6/0.49.0 (https://k6.io/)") == "k6/"
      assert UserAgent.bot_marker("Mozilla/5.0") == "bare"
    end

    test "is nil for a browser or no header" do
      refute UserAgent.bot_marker(
               "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
             )

      refute UserAgent.bot_marker(nil)
      refute UserAgent.bot_marker("")
    end
  end

  describe "bot_name/1" do
    test "is the product token carrying the marker, without its version" do
      for {ua, name} <- [
            {"Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)",
             "Googlebot"},
            {"Mozilla/5.0 (Linux; Android 6.0.1; Nexus 5X Build/MMB29P) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)",
             "Googlebot"},
            {"Mozilla/5.0 AppleWebKit/537.36 (KHTML, like Gecko; compatible; GPTBot/1.2; +https://openai.com/gptbot)",
             "GPTBot"},
            {"Mozilla/5.0 (compatible; AhrefsBot/7.0; +http://ahrefs.com/robot/)", "AhrefsBot"},
            {"Mozilla/5.0 (compatible; bingbot/2.0; +http://www.bing.com/bingbot.htm)",
             "bingbot"},
            {"curl/8.4.0", "curl"},
            {"python-requests/2.31.0", "python-requests"},
            {"Java/17.0.2", "Java"},
            {"Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 HeadlessChrome/120.0.0.0 Safari/537.36",
             "HeadlessChrome"},
            {"facebookexternalhit/1.1 (+http://www.facebook.com/externalhit_uatext.php)",
             "facebookexternalhit"},
            {"k6/0.49.0 (https://k6.io/)", "k6"},
            # The matched marker is only in the URL; the product token names it.
            {"Mozilla/5.0 AppleWebKit/537.36 (KHTML, like Gecko); compatible; ChatGPT-User/1.0; +https://openai.com/bot",
             "ChatGPT-User"},
            {"Mozilla/5.0 (compatible; DuckDuckBot-Https/1.1; https://duckduckgo.com/duckduckbot)",
             "DuckDuckBot-Https"},
            {"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_10_1) AppleWebKit/600.2.5 (KHTML, like Gecko) Version/8.0.2 Safari/600.2.5 (Amazonbot/0.1; +https://developer.amazon.com/support/amazonbot)",
             "Amazonbot"},
            {"CCBot/2.0 (https://commoncrawl.org/faq/)", "CCBot"},
            {"Mozilla/5.0 AppleWebKit/537.36 (KHTML, like Gecko; compatible; PerplexityBot/1.0; +https://perplexity.ai/perplexitybot)",
             "PerplexityBot"},
            {"meta-externalagent/1.1 (+https://developers.facebook.com/docs/sharing/webmasters/crawler)",
             "meta-externalagent"},
            {"Mozilla/5.0", "bare"}
          ] do
        assert UserAgent.bot_name(ua) == name, "#{ua} → #{inspect(UserAgent.bot_name(ua))}"
      end
    end

    test "never a URL or an address" do
      # The only token carrying the marker is a link: the marker stands in.
      assert UserAgent.bot_name("Mozilla/5.0 (+https://example.com/bot.html)") == "bot"
      assert UserAgent.bot_name("MyCrawler (admin@crawl.example)") == "crawl"
    end

    test "never a host, an IP address or a long number" do
      assert UserAgent.bot_name("ads.example.com/bot") == "bot"
      assert UserAgent.bot_name("192.168.7.42bot/2.1") == "bot"
      assert UserAgent.bot_name("call 555-867-5309x12bot/1") == "bot"
      assert UserAgent.bot_name("Bot12345678/1.0") == "bot"
      assert UserAgent.bot_name("Customer-AliceBot/1") == "bot"
      assert UserAgent.bot_name("private.example/bot") == "bot"
      # Real crawler names with a dot or a few digits are kept.
      assert UserAgent.bot_name("Mozilla/5.0 (compatible; Mail.RU_Bot/2.0)") == "Mail.RU_Bot"
      assert UserAgent.bot_name("Mozilla/5.0 (compatible; MJ12bot/v1.4.8)") == "MJ12bot"
      assert UserAgent.bot_name("Mozilla/5.0 (compatible; 360Spider)") == "360Spider"
    end

    test "is short and plain" do
      name = UserAgent.bot_name("Super<script>" <> String.duplicate("x", 100) <> "bot/1.0")
      assert String.length(name) <= 40
      assert name =~ ~r/\A[A-Za-z0-9._-]+\z/
    end

    test "is nil for a browser or no header" do
      refute UserAgent.bot_name(@chrome)
      refute UserAgent.bot_name(nil)
      refute UserAgent.bot_name("")
    end
  end
end
