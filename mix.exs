defmodule AshClickhouse.MixProject do
  use Mix.Project

  def project do
    [
      app: :ash_clickhouse,
      version: "0.9.0",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      test_paths: ["test"],
      test_load_filters: [&String.ends_with?(&1, "_test.exs")],
      test_ignore_filters: [&String.starts_with?(&1, "test/support/")],
      dialyzer: [
        plt_add_apps: [:ex_unit, :mix],
        flags: [:unmatched_returns, :error_handling, :underspecs]
      ],
      name: "AshClickhouse",
      source_url: "https://github.com/ohhi-vn/ash_clickhouse",
      homepage_url: "https://ohhi.vn",
      docs: docs(),
      package: package(),
      elixirc_paths: elixirc_paths(Mix.env()),
      test_coverage: [
        tool: Mix.Tasks.Test.Coverage,
        output: "cover",
        # 85% is the suite floor. Deliberately not chased per module:
        # generated `Inspect.*` implementations emitted by `use
        # Ash.Query.Function`, and defensive rescue/shutdown branches that
        # only run on malformed input or process teardown.
        summary: [threshold: 85]
      ],
      consolidate_protocols: Mix.env() != :test,
      test_elixirc_options: [debug_info: true]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib"]
  defp elixirc_paths(_), do: ["lib"]

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger],
      mod: {AshClickhouse.Application, []}
    ]
  end

  def cli do
    [
      preferred_envs: [
        quality: :test,
        coveralls: :test,
        "test.ci": :test,
        "test.unit": :test,
        "test.integration": :test,
        "test.integration.direct": :test,
        "test.integration.apple_container": :test
      ]
    ]
  end

  defp package do
    [
      description: "An Ash Framework data layer for ClickHouse",
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" => "https://github.com/ohhi-vn/ash_clickhouse",
        "Documentation" => "https://hexdocs.pm/ash_clickhouse",
        "ClickHouse" => "https://clickhouse.com/",
        "Ash Framework" => "https://ash-hq.org/"
      },
      files: ~w(lib .formatter.exs mix.exs README* LICENSE* CHANGELOG.md)
    ]
  end

  defp docs do
    [
      main: "AshClickhouse",
      extras: [
        "README.md",
        "CHANGELOG.md",
        "guides/getting-started.md",
        "guides/resources.md",
        "guides/configuration.md",
        "guides/migrations.md",
        "guides/querying.md",
        "guides/multitenancy.md",
        "guides/types.md",
        "guides/telemetry.md",
        "guides/limitations.md"
      ],
      groups_for_extras: [
        Guides: [
          "guides/getting-started.md",
          "guides/resources.md",
          "guides/configuration.md",
          "guides/migrations.md",
          "guides/querying.md",
          "guides/multitenancy.md",
          "guides/types.md",
          "guides/telemetry.md",
          "guides/limitations.md"
        ]
      ],
      groups_for_modules: [
        Core: [
          AshClickhouse,
          AshClickhouse.DataLayer,
          AshClickhouse.Query
        ],
        "Schema & Migrations": [
          AshClickhouse.Migration,
          AshClickhouse.MigrationGenerator,
          AshClickhouse.MigrationRunner,
          AshClickhouse.Release,
          AshClickhouse.Schema
        ],
        "Data Layer Modules": [
          AshClickhouse.DataLayer.Aggregate,
          AshClickhouse.DataLayer.Calculations,
          AshClickhouse.DataLayer.Dsl,
          AshClickhouse.DataLayer.Dsl.Macros,
          AshClickhouse.DataLayer.Insert,
          AshClickhouse.DataLayer.QueryBuilder,
          AshClickhouse.DataLayer.Record,
          AshClickhouse.DataLayer.Types,
          AshClickhouse.Functions.Match
        ],
        "Repo & Connection": [
          AshClickhouse.Connection,
          AshClickhouse.Identifier,
          AshClickhouse.Repo
        ],
        "Mix Tasks & Extensions": [
          AshClickhouse.DataLayer.Extension,
          Mix.Tasks.AshClickhouse.Helpers,
          Mix.Tasks.AshClickhouse.Migrate,
          Mix.Tasks.AshClickhouse.Setup
        ],
        Observability: [
          AshClickhouse.Telemetry
        ],
        "Error Handling": [
          AshClickhouse.Error,
          AshClickhouse.Error.ClickhouseError,
          AshClickhouse.Error.ConfigurationError,
          AshClickhouse.Error.QueryError
        ]
      ]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:ash, "~> 3.36"},
      {:clickhouse, "~> 0.32"},
      {:telemetry, "~> 1.0"},
      {:jason, "~> 1.4", optional: true},
      {:decimal, "~> 3.2", optional: true},
      {:testcontainer_ex, "== 0.7.2", only: [:test]},

      # Dev / docs
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},

      # Code quality
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_dna, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  # The fast CI gate shared by CI and local development. Dialyzer is kept out
  # of this alias and runs as its own CI job because building the PLT is slow.
  defp quality_steps do
    [
      "format --check-formatted",
      "compile --warnings-as-errors",
      "credo --strict",
      "test --exclude integration"
    ]
  end

  defp aliases do
    [
      "test.ci": quality_steps(),
      test: ["test --exclude integration"],
      "test.unit": ["test --exclude integration"],
      "test.integration": ["test --only integration"],
      "test.integration.direct": [
        "test --only integration --seed 0"
      ],
      "test.integration.apple_container": [
        "run --eval \"System.put_env(\"CONTAINER_ENGINE\", \"apple_container\")\"",
        "test --only integration"
      ],
      # Testing & Coverage
      coveralls: ["test --cover"],
      # Code Quality
      quality: quality_steps()
    ]
  end
end
