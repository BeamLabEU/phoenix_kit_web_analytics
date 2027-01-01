defmodule PhoenixKitWebAnalytics.MixProject do
  use Mix.Project

  @version "0.15.0"
  @source_url "https://github.com/BeamLabEU/phoenix_kit_web_analytics"

  def project do
    [
      app: :phoenix_kit_web_analytics,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),

      # Hex
      description:
        "Privacy-first, cookieless web analytics module for PhoenixKit — server-side page view " <>
          "tracking with no client-side JavaScript required",
      package: package(),

      # Dialyzer
      dialyzer: [plt_add_apps: [:phoenix_kit, :mix]],

      # Docs
      name: "PhoenixKitWebAnalytics",
      source_url: @source_url,
      homepage_url: @source_url,
      docs: docs()
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  # test/support/ is compiled only in :test so DataCase and TestRepo
  # don't leak into the published package.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp aliases do
    [
      quality: ["format", "credo --strict", "dialyzer"],
      "quality.ci": ["format --check-formatted", "credo --strict", "dialyzer"],
      precommit: [
        "compile --force --warnings-as-errors",
        "deps.unlock --check-unused",
        # Scan for retired Hex deps. Run via `cmd` so Hex bootstraps in a fresh
        # process — the hex.* archive tasks aren't resolvable via Mix.Task.run
        # inside an alias.
        "cmd mix hex.audit",
        "quality.ci",
        # The docs `mix hex.publish` builds: a broken reference fails here,
        # not as a warning during the release.
        "docs --warnings-as-errors"
      ],
      "test.setup": [
        "ecto.create --quiet -r PhoenixKitWebAnalytics.Test.Repo"
      ],
      "test.reset": [
        "ecto.drop --quiet -r PhoenixKitWebAnalytics.Test.Repo",
        "test.setup"
      ]
    ]
  end

  # phoenix_kit deps resolve from Hex by default. For cross-repo work against a
  # local checkout, export <APP>_PATH — e.g. PHOENIX_KIT_PATH=../phoenix_kit.
  # Unset => the published pin, so mix hex.publish is unaffected.
  defp pk_dep(app, requirement, opts \\ []) do
    env_var = String.upcase(Atom.to_string(app)) <> "_PATH"

    case System.get_env(env_var) do
      nil when opts == [] -> {app, requirement}
      nil -> {app, requirement, opts}
      path -> {app, [path: path, override: true] ++ opts}
    end
  end

  defp deps do
    [
      # PhoenixKit provides the Module behaviour, Settings API, RepoHelper, the
      # admin shell, and `PhoenixKit.Migrations.Postgres.Helpers` (used by the
      # migration coordinator). Floor 3.15.0; ceiling open through every core 3.x.
      # 3.15.0 is the first core with `PhoenixKit.Migrations.ModuleChain` (the
      # migration-version reader), `Date.for_viewer/3`, `cursor_pager`, the plain
      # `stat_card` and the `bar_chart` overlay readout.
      pk_dep(:phoenix_kit, ">= 3.15.0 and < 4.0.0"),

      # Admin LiveViews.
      {:phoenix_live_view, "~> 1.1"},

      # The tracking plug and the beacon/pixel controller.
      {:plug, "~> 1.15"},

      # Event + rollup schemas and the aggregation queries.
      {:ecto_sql, "~> 3.10"},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},

      # HTML parser for Phoenix.LiveViewTest in LiveView smoke tests
      {:lazy_html, ">= 0.1.0", only: :test}
    ] ++ console_test_dep()
  end

  # The reader of `console_items/0` (the console's site side) is the
  # phoenix_kit_console package, which is no dependency of this module: the
  # host adds it. Its tests run against a local checkout only, as a test-only
  # dep: PHOENIX_KIT_CONSOLE_PATH=../phoenix_kit_console (unset, those tests are
  # excluded; see test/test_helper.exs). Never set for a publish.
  defp console_test_dep do
    case System.get_env("PHOENIX_KIT_CONSOLE_PATH") do
      nil -> []
      path -> [{:phoenix_kit_console, path: path, only: :test}]
    end
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      # `priv` holds the gettext catalogues and the optional client script.
      files: ~w(lib priv .formatter.exs mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: ["README.md", "CHANGELOG.md"],
      # Internal (`@moduledoc false` / `@doc false`), but named in public docs
      # so a reader of the source can find them: shown as code, not linked.
      skip_code_autolink_to: [
        "PhoenixKitWebAnalytics.Ring",
        "PhoenixKitWebAnalytics.Dimensions.bots_total/1"
      ]
    ]
  end
end
