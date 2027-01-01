defmodule Mix.Tasks.Dia.Album.Create do
  @shortdoc "Creates a DIA album from indexed series"
  @moduledoc """
  Creates a DIA album, optionally seeding it with series ids and a query filter.

      mix dia.album.create "Brain MR" --series 1,2 --description "Glioma baseline"
      mix dia.album.create "Lung CT" --series 3 --filter '{"modality":"CT"}' --deidentify-default

  Options:
    --description TEXT        album description
    --series IDS              comma-separated series ids (repeatable)
    --filter JSON             query filter JSON stored on the album
    --deidentify-default      default de-identification flag for share links
  """
  use Mix.Task

  alias Dia.CLI

  @switches [description: :string, series: :keep, filter: :string, deidentify_default: :boolean]

  @usage "Usage: mix dia.album.create NAME [--description TEXT] [--series 1,2,3] [--filter JSON] [--deidentify-default]"

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")

    {opts, positional, invalid} = OptionParser.parse(args, strict: @switches)

    cond do
      invalid != [] ->
        Mix.raise("Invalid option(s): " <> Enum.map_join(invalid, ", ", fn {opt, _} -> opt end))

      match?([_], positional) ->
        [name] = positional

        series_ids =
          opts
          |> Keyword.get_values(:series)
          |> Enum.flat_map(&String.split(&1, ",", trim: true))
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))

        result =
          CLI.album_create(name,
            description: opts[:description],
            series_ids: series_ids,
            filter_json: opts[:filter],
            deidentify_default: opts[:deidentify_default]
          )

        case result do
          {:ok, album} -> Mix.shell().info(CLI.format_album(album))
          {:error, reason} -> Mix.raise(CLI.format_error(reason))
        end

      true ->
        Mix.raise(@usage)
    end
  end
end
