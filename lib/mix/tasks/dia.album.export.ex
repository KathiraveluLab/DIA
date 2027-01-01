defmodule Mix.Tasks.Dia.Album.Export do
  @shortdoc "Exports an album cohort manifest as JSON or CSV"
  @moduledoc """
  Exports an album's cohort manifest to stdout or a file.

      mix dia.album.export 4 --format json
      mix dia.album.export 4 --format csv --out manifest.csv

  Options:
    --format json|csv    manifest format (default: json)
    --out FILE           write the manifest to FILE instead of stdout
  """
  use Mix.Task

  alias Dia.CLI

  @switches [format: :string, out: :string]
  @usage "Usage: mix dia.album.export ALBUM_ID [--format json|csv] [--out FILE]"

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")

    {opts, positional, invalid} = OptionParser.parse(args, strict: @switches)

    cond do
      invalid != [] ->
        Mix.raise("Invalid option(s): " <> Enum.map_join(invalid, ", ", fn {opt, _} -> opt end))

      match?([_], positional) ->
        [album_id] = positional
        format = opts[:format] || "json"

        case CLI.album_export(album_id, format) do
          {:ok, manifest} ->
            write_output(manifest, format, opts[:out])

          {:error, reason} ->
            Mix.raise(CLI.format_error(reason))
        end

      true ->
        Mix.raise(@usage)
    end
  end

  defp write_output(manifest, _format, nil) do
    Mix.shell().info(String.trim_trailing(manifest))
  end

  defp write_output(manifest, format, path) do
    case File.write(path, manifest) do
      :ok ->
        Mix.shell().info("Wrote #{format} manifest to #{path}")

      {:error, reason} ->
        Mix.raise("Could not write #{path}: #{inspect(reason)}")
    end
  end
end
