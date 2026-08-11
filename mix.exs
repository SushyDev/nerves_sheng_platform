defmodule NervesShengPlatform.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/SushyDev/nerves_sheng_platform"

  def project do
    [
      app: :nerves_sheng_platform,
      version: @version,
      elixir: "~> 1.14",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: description(),
      package: package(),
      docs: docs(),
      name: "NervesShengPlatform"
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp description do
    """
    Real GPT/UFS-LUN A/B updates, self-healing data-partition provisioning,
    and hardware identification for nerves_system_sheng (Xiaomi Pad 6S Pro).
    """
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" => @source_url,
        "nerves_system_sheng" => "https://github.com/SushyDev/nerves_system_sheng"
      }
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md", "CHANGELOG.md"],
      source_ref: "v#{@version}",
      source_url: @source_url
    ]
  end

  defp deps do
    [
      {:nerves_runtime, "~> 0.13"},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false}
    ]
  end
end
