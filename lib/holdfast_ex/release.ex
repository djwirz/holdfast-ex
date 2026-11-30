defmodule HoldfastEx.Release do
  @moduledoc """
  What a release needs to do without Mix. The host runs `migrate/0` before each
  deploy: `bin/holdfast_ex eval "HoldfastEx.Release.migrate()"`.
  """

  @app :holdfast_ex

  def migrate do
    _ = Application.load(@app)

    for repo <- Application.fetch_env!(@app, :ecto_repos) do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end

    :ok
  end
end
