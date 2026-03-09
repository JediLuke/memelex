defmodule Memelex.My.Images do
  @moduledoc """
  API module for saving important images (JPGs, etc.) in the memex.

  By default, images are copied into the memex's own `/images` directory
  so that the memex owns its own copy of the file.
  """

  @tag "my_images"

  @doc """
  Save an image by copying it into the memex and creating a tidbit.
  Derives the title from the filename.

  ## Examples

      Memelex.My.Images.save("/home/luke/downloads/receipt.jpg")
      # Copies to memex/images/{uuid}.jpg and creates tidbit with title "receipt.jpg"

  """
  def save(source_path) when is_binary(source_path) do
    title = Path.basename(source_path)
    save(source_path, title)
  end

  @doc """
  Save an image with a custom title.

  ## Examples

      Memelex.My.Images.save("/home/luke/downloads/receipt.jpg", "Tax receipt 2024")

  """
  def save(source_path, title) when is_binary(source_path) and is_binary(title) do
    save(source_path, title, [])
  end

  @doc """
  Save an image with a custom title and additional tags.

  ## Examples

      Memelex.My.Images.save("/path/to/photo.jpg", "Family photo", ["family", "2024"])

  """
  def save(source_path, title, extra_tags) when is_binary(source_path) and is_binary(title) and is_list(extra_tags) do
    uuid = UUID.uuid4()
    extension = Path.extname(source_path)
    dest_path = build_image_path(uuid, extension)

    ensure_images_directory_exists()

    case File.cp(source_path, dest_path) do
      :ok ->
        %{
          title: title,
          type: ["external", "image/jpeg"],
          data: %{"file_path" => dest_path},
          tags: extra_tags
        }
        |> merge_tags()
        |> Memelex.My.Wiki.new()

      {:error, reason} ->
        {:error, "Failed to copy image: #{inspect(reason)}"}
    end
  end

  @doc """
  Create an image tidbit that references an external file WITHOUT copying.
  Use this when you want to link to an image in-place rather than copying it.

  ## Examples

      Memelex.My.Images.link("/media/external-drive/photo.jpg", "Photo on external drive")

  """
  def link(file_path, title) when is_binary(file_path) and is_binary(title) do
    link(file_path, title, [])
  end

  def link(file_path, title, extra_tags) when is_binary(file_path) and is_binary(title) and is_list(extra_tags) do
    %{
      title: title,
      type: ["external", "image/jpeg"],
      data: %{"file_path" => file_path},
      tags: extra_tags
    }
    |> merge_tags()
    |> Memelex.My.Wiki.new()
  end

  @doc """
  List all image tidbits.
  """
  def all do
    {:ok, tidbits} = GenServer.call(Memelex.WikiServer, :list_all)
    Enum.filter(tidbits, &Enum.member?(&1.tags, @tag))
  end

  @doc """
  List all image tidbits (alias for all/0).
  """
  def list, do: all()

  # Private helpers

  defp build_image_path(uuid, extension) do
    Memelex.Utils.ToolBag.images_directory()
    |> Path.join("#{uuid}#{extension}")
  end

  defp ensure_images_directory_exists do
    dir = Memelex.Utils.ToolBag.images_directory()
    if not File.exists?(dir) do
      File.mkdir_p!(dir)
    end
  end

  defp merge_tags(%{tags: tlist} = params) when is_list(tlist) do
    params |> Map.merge(%{tags: tlist ++ [@tag]})
  end

  defp merge_tags(params) do
    params |> Map.merge(%{tags: [@tag]})
  end
end
