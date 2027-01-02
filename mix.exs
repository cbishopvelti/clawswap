defmodule Clawswap.MixProject do
  use Mix.Project

  def project do
    [
      app: :clawswap,
      version: "0.2.0",
      # Hologram needs 1.19; the rest of clawswap is plain OTP.
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      compilers: Mix.compilers() ++ [:hologram],
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: [
        # The browser tests, in test/integration. See README.md's Tests.
        "test.integration": ["test --only integration"]
      ]
    ]
  end

  def cli, do: [preferred_envs: ["test.integration": :test]]

  def application do
    [mod: {Clawswap.Application, []}, extra_applications: [:logger, :inets, :ssl, :public_key]]
  end

  # The OpenDeck plugin's keys are compiled in too: the page draws the same images on a deck it drives
  # over WebHID.
  @deck "opendeck/dev.clawswap.sdPlugin/bin"

  defp elixirc_paths(:test), do: ["app", "lib", @deck, "test/support"]
  defp elixirc_paths(_), do: ["app", "lib", @deck]

  defp deps do
    [
      {:bandit, "~> 1.5"},
      {:hologram, "~> 0.13.6"},
      {:jason, "~> 1.4"},
      {:phoenix, "~> 1.7"},
      # Drives Chrome through chromedriver, for walkthroughs (Clawswap.Walkthrough) and the browser tests.
      {:wallaby, "~> 0.30", runtime: false},
      {:yaml_elixir, "~> 2.11"}
    ]
  end
end
