defmodule ValidEmail.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source "https://github.com/ReftechSoftware/validemail-elixir"

  def project do
    [
      app: :validemail_client,
      version: @version,
      elixir: "~> 1.15",
      name: "ValidEmail",
      description:
        "Official Elixir client for the ValidEmail email verification API. " <>
          "Checks whether an email address can receive mail: one address at sign-up, or a whole list.",
      source_url: @source,
      homepage_url: "https://validemail.net",
      deps: deps(),
      docs: [main: "readme", extras: ["README.md"], source_ref: "v#{@version}"],
      package: [
        licenses: ["MIT"],
        links: %{
          "Website" => "https://validemail.net",
          "GitHub" => @source,
          "API reference" => "https://validemail.net/Docs/response-guide"
        },
        files: ["lib", "mix.exs", "README.md", "LICENSE"]
      ]
    ]
  end

  def application, do: [extra_applications: [:logger]]

  defp deps do
    [
      {:req, "~> 0.5"},
      {:jason, "~> 1.4"},
      {:nimble_csv, "~> 1.2"},
      {:plug, "~> 1.16", only: :test},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false}
    ]
  end
end
