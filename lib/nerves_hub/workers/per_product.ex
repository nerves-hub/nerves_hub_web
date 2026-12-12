defmodule NervesHub.Workers.PerProduct do
  @moduledoc """
  Queues a worker's job for each of a list of products, as a cron run does
  when it hands each product its own job, in the same few queries however
  many products there are.

  A product that already has a job from the worker waiting or running (any
  of Oban's `:incomplete` states), however long ago it was queued, gets no
  other, so checks that fall behind don't pile up. `Oban.insert/1` does the
  same with `unique: [period: :infinity, keys: [:product_id], states:
  :incomplete]`, but in a transaction of five queries per job, and
  `Oban.insert_all/1` ignores `unique` on the basic engine. So this reads the
  products already queued once and inserts the rest together, under a lock on
  the worker so two runs at once can't both queue a product.

  A job `Oban.insert/1` queues for one of the products at the same moment
  takes Oban's own lock, not this one, so that product can end up with two.
  Only `Workers.ComputeAnomalyBands` is queued that way too, as a product is
  switched on (`Anomalies.switch/2`), and working its ranges out twice does
  no harm.
  """

  import Ecto.Query

  alias NervesHub.Repo

  @doc """
  Queues `worker`'s job, with `%{product_id: id}` as its args, for each
  product in `product_ids` that has none waiting or running.
  """
  @spec queue(module(), [pos_integer()]) :: :ok
  def queue(_worker, []), do: :ok

  def queue(worker, product_ids) do
    name = Oban.Worker.to_string(worker)

    {:ok, _jobs} =
      Repo.transact(fn ->
        _ = Repo.query!("SELECT pg_advisory_xact_lock($1)", [:erlang.phash2({__MODULE__, name})])

        queued =
          Oban.Job
          |> where([j], j.worker == ^name)
          |> where([j], j.state in ^Enum.map(Oban.Job.unique_states(:incomplete), &to_string/1))
          |> select([j], j.args["product_id"])
          |> Repo.all()
          |> MapSet.new()

        jobs =
          product_ids
          |> Enum.uniq()
          |> Enum.reject(&MapSet.member?(queued, &1))
          |> Enum.map(&worker.new(%{product_id: &1}))
          |> Oban.insert_all()

        {:ok, jobs}
      end)

    :ok
  end
end
