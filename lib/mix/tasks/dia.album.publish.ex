defmodule Mix.Tasks.Dia.Album.Publish do
  @shortdoc "Publishes an album to a remote Kheops server via STOW-RS (Mode A)"
  @moduledoc """
  Publishes an album to Kheops synchronously. The bearer token is read from an
  environment variable and never printed or stored in SQLite.

      KHEOPS_TOKEN=... mix dia.album.publish 4 --base-url https://demo.kheops.online --album-name "Brain MR"
      KHEOPS_TOKEN=... mix dia.album.publish 4 --base-url https://demo.kheops.online --album-name "Brain MR" --no-deidentify

  Options:
    --base-url URL             Kheops base URL (required)
    --album-name NAME          remote album name (required)
    --deidentify               apply PS3.15 de-identification and UID remapping (default)
    --no-deidentify            upload instances as-is
    --token-env VAR            environment variable holding the bearer token (default: KHEOPS_TOKEN)
    --json                     print machine-readable JSON
  """
  use Mix.Task

  alias Dia.CLI

  @switches [
    base_url: :string,
    album_name: :string,
    deidentify: :boolean,
    token_env: :string,
    json: :boolean
  ]

  @usage "Usage: mix dia.album.publish ALBUM_ID --base-url URL --album-name NAME [--no-deidentify] [--token-env VAR] [--json]"

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")

    {opts, positional, invalid} = OptionParser.parse(args, strict: @switches)

    cond do
      invalid != [] ->
        Mix.raise("Invalid option(s): " <> Enum.map_join(invalid, ", ", fn {opt, _} -> opt end))

      not match?([_], positional) or not is_binary(opts[:base_url]) or
          not is_binary(opts[:album_name]) ->
        Mix.raise(@usage)

      true ->
        [album_id] = positional
        token_env = opts[:token_env] || "KHEOPS_TOKEN"
        token = fetch_token!(token_env)

        result =
          CLI.album_publish(album_id,
            base_url: opts[:base_url],
            album_name: opts[:album_name],
            deidentify: Keyword.get(opts, :deidentify, true),
            token: token
          )

        case result do
          {:ok, job} ->
            if opts[:json] do
              Mix.shell().info(Jason.encode!(job, pretty: true))
            else
              Mix.shell().info(CLI.format_publish(job))
            end

          {:error, reason} ->
            Mix.raise(CLI.format_error(reason))
        end
    end
  end

  defp fetch_token!(token_env) do
    case System.get_env(token_env) do
      value when is_binary(value) and value != "" ->
        value

      _ ->
        Mix.raise(
          "Environment variable #{token_env} is not set. Export a Kheops bearer token there (or pass --token-env VAR)."
        )
    end
  end
end
