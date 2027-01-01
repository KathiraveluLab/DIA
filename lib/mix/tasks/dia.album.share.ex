defmodule Mix.Tasks.Dia.Album.Share do
  @shortdoc "Creates, lists, or revokes Mode B virtual DICOMweb share links"
  @moduledoc """
  Creates a capability-scoped Mode B share link for an album, or lists/revokes
  existing links.

      mix dia.album.share 4 --label "Collaborator OHIF link" --expires-hours 168
      mix dia.album.share 4 --label "De-identified link" --deidentify
      mix dia.album.share --list 4
      mix dia.album.share --revoke 2

  The Phoenix server must be running to serve `/dicomweb/albums/:token` to OHIF.

  Options:
    --label TEXT          label for the new share link
    --deidentify          enable PS3.15 de-identification (default: album default)
    --no-deidentify       disable de-identification
    --expires-hours N     link lifetime in hours (omitted: never expires)
    --list ALBUM_ID       list existing share links for an album
    --revoke LINK_ID      revoke an existing share link
    --json                print machine-readable JSON
  """
  use Mix.Task

  alias Dia.CLI

  @switches [
    label: :string,
    deidentify: :boolean,
    expires_hours: :integer,
    list: :integer,
    revoke: :integer,
    json: :boolean
  ]

  @usage "Usage: mix dia.album.share ALBUM_ID --label LABEL [--deidentify | --no-deidentify] [--expires-hours N] [--json] | mix dia.album.share --list ALBUM_ID | mix dia.album.share --revoke LINK_ID"

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")

    {opts, positional, invalid} = OptionParser.parse(args, strict: @switches)

    cond do
      invalid != [] ->
        Mix.raise("Invalid option(s): " <> Enum.map_join(invalid, ", ", fn {opt, _} -> opt end))

      is_integer(opts[:revoke]) and positional == [] and not is_integer(opts[:list]) ->
        CLI.album_share_revoke(opts[:revoke])
        |> handle(opts[:json], &CLI.format_share/1)

      is_integer(opts[:list]) and positional == [] and not is_integer(opts[:revoke]) ->
        CLI.album_share_list(opts[:list])
        |> handle_list(opts[:json])

      match?([_], positional) and is_binary(opts[:label]) and not is_integer(opts[:revoke]) and
          not is_integer(opts[:list]) ->
        [album_id] = positional

        CLI.album_share(album_id,
          label: opts[:label],
          deidentify: opts[:deidentify],
          expires_hours: opts[:expires_hours]
        )
        |> handle(opts[:json], &CLI.format_share/1)

      true ->
        Mix.raise(@usage)
    end
  end

  defp handle({:ok, data}, true, _formatter),
    do: Mix.shell().info(Jason.encode!(data, pretty: true))

  defp handle({:ok, data}, _json, formatter), do: Mix.shell().info(formatter.(data))
  defp handle({:error, reason}, _json, _formatter), do: Mix.raise(CLI.format_error(reason))

  defp handle_list({:ok, links}, true), do: Mix.shell().info(Jason.encode!(links, pretty: true))
  defp handle_list({:ok, links}, _json), do: Mix.shell().info(CLI.format_share_list(links))
  defp handle_list({:error, reason}, _json), do: Mix.raise(CLI.format_error(reason))
end
