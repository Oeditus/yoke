defmodule Yoke.Integration.Builtins.Database do
  @moduledoc """
  Built-in strictly read-only Database Inspector integration for Yoke
  (PostgreSQL via `psql` and SQLite via `sqlite3`).

  Safety guarantees:
    * Every exposed tool is declared `read_only: true`.
    * SQL statements are validated before execution and mutating statements
      (`INSERT`, `UPDATE`, `DELETE`, `DROP`, `ALTER`, `TRUNCATE`, `CREATE`,
      `GRANT`, `REVOKE`, `VACUUM`, `ATTACH`, `DETACH`, `REPLACE`, `COPY`,
      `CALL`, `DO`) are refused.
    * PostgreSQL queries run inside `BEGIN TRANSACTION READ ONLY; ...; ROLLBACK;`.
    * SQLite queries run with `sqlite3 -readonly`.
  """

  @behaviour Yoke.Integration.Behaviour

  @forbidden_sql_regex ~r/\b(INSERT|UPDATE|DELETE|DROP|ALTER|TRUNCATE|CREATE|GRANT|REVOKE|VACUUM|ATTACH|DETACH|REPLACE|COPY|CALL|DO|MERGE|REINDEX)\b/i

  @impl true
  def id, do: "db"

  @impl true
  def description,
    do: "Read-only PostgreSQL / SQLite database inspector (tables, schema, query, explain)"

  @impl true
  def config_schema do
    %{
      credentials: [
        %{
          key: "url",
          env: "DATABASE_URL",
          secret: true,
          required: true,
          doc: "PostgreSQL URL (postgres://...) or SQLite path (sqlite:///path/to/db.sqlite3)"
        }
      ],
      options: [
        %{key: "max_rows", default: 100, doc: "Soft row limit hint for queries"}
      ]
    }
  end

  @impl true
  def init(%{credentials: creds, options: opts}) do
    url = Map.get(creds, "url")
    runner = Map.get(opts, "runner", &default_runner/3)

    case parse_connection(url) do
      {:ok, adapter, target} ->
        {:ok,
         %{
           adapter: adapter,
           target: target,
           runner: runner,
           max_rows: Map.get(opts, "max_rows", 100)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def health_check(state) do
    case run_sql(state, "SELECT 1;") do
      {:ok, _} -> {:ok, "Read-only #{state.adapter} connection is healthy."}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def tools(state) do
    [
      %{
        name: "db_list_tables",
        description: "List all user tables in the configured PostgreSQL or SQLite database.",
        read_only: true,
        parameters: %{type: "object", properties: %{}, required: []},
        execute: fn _args -> exec_list_tables(state) end
      },
      %{
        name: "db_describe_table",
        description: "Inspect columns, data types, nullability, and defaults for a table.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            table: %{
              type: "string",
              description: "Table name (optionally schema.table for Postgres)"
            }
          },
          required: ["table"]
        },
        execute: fn args -> exec_describe_table(state, args) end
      },
      %{
        name: "db_query",
        description: "Execute a strictly read-only SQL query (SELECT / WITH / VALUES / SHOW).",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            sql: %{type: "string", description: "Read-only SQL query"}
          },
          required: ["sql"]
        },
        execute: fn args -> exec_query(state, args) end
      },
      %{
        name: "db_explain_query",
        description:
          "Return the query execution plan (EXPLAIN) for a read-only SQL query without mutating data.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            sql: %{type: "string", description: "Read-only SQL query to explain"}
          },
          required: ["sql"]
        },
        execute: fn args -> exec_explain_query(state, args) end
      }
    ]
  end

  @doc "Validates that `sql` is a safe, single-statement read-only query."
  @spec validate_read_only_sql(String.t()) :: :ok | {:error, String.t()}
  def validate_read_only_sql(sql) when is_binary(sql) do
    cleaned = strip_comments_and_strings(sql) |> String.trim() |> String.trim_trailing(";")

    cond do
      cleaned == "" ->
        {:error, "SQL query cannot be empty"}

      String.contains?(cleaned, ";") ->
        {:error, "Multi-statement SQL is not allowed in read-only db_query"}

      Regex.match?(@forbidden_sql_regex, cleaned) ->
        {:error, "Refusing non-read-only SQL statement (mutating keywords are blocked)"}

      not Regex.match?(~r/^\s*(SELECT|WITH|EXPLAIN|SHOW|VALUES|PRAGMA\s+table_info)\b/i, cleaned) ->
        {:error, "Only SELECT, WITH, EXPLAIN, SHOW, and VALUES queries are permitted"}

      true ->
        :ok
    end
  end

  def validate_read_only_sql(_), do: {:error, "SQL must be a string"}

  # ---------------------------------------------------------------------
  # Tool executors
  # ---------------------------------------------------------------------

  defp exec_list_tables(%{adapter: :postgres} = state) do
    sql =
      "SELECT table_schema, table_name FROM information_schema.tables " <>
        "WHERE table_schema NOT IN ('pg_catalog', 'information_schema') ORDER BY 1, 2"

    run_sql(state, sql)
  end

  defp exec_list_tables(%{adapter: :sqlite} = state) do
    run_sql(
      state,
      "SELECT name, type FROM sqlite_master WHERE type IN ('table', 'view') ORDER BY name"
    )
  end

  defp exec_describe_table(state, args) do
    with {:ok, table} <- validate_identifier(Map.get(args, "table")) do
      case state.adapter do
        :postgres ->
          {schema, name} = split_schema_table(table)

          sql =
            "SELECT column_name, data_type, is_nullable, column_default " <>
              "FROM information_schema.columns " <>
              "WHERE table_schema = '#{schema}' AND table_name = '#{name}' " <>
              "ORDER BY ordinal_position"

          run_sql(state, sql)

        :sqlite ->
          run_sql(state, "PRAGMA table_info(\"#{table}\")")
      end
    end
  end

  defp exec_query(state, args) do
    with {:ok, sql} <- require_nonblank(args, "sql"),
         :ok <- validate_read_only_sql(sql) do
      run_sql(state, sql)
    end
  end

  defp exec_explain_query(state, args) do
    with {:ok, sql} <- require_nonblank(args, "sql"),
         :ok <- validate_read_only_sql(sql) do
      clean = sql |> String.trim() |> String.trim_trailing(";")

      explain_sql =
        case state.adapter do
          :postgres -> "EXPLAIN #{clean}"
          :sqlite -> "EXPLAIN QUERY PLAN #{clean}"
        end

      run_sql(state, explain_sql)
    end
  end

  # ---------------------------------------------------------------------
  # Execution & parsing helpers
  # ---------------------------------------------------------------------

  defp run_sql(%{adapter: :postgres, target: url, runner: runner}, sql) do
    wrapped =
      "BEGIN TRANSACTION READ ONLY; #{String.trim_trailing(String.trim(sql), ";")}; ROLLBACK;"

    args = [url, "-v", "ON_ERROR_STOP=1", "-P", "pager=off", "-c", wrapped]

    case runner.("psql", args, stderr_to_stdout: true) do
      {out, 0} -> {:ok, String.trim(out)}
      {out, code} -> {:error, "psql exited with status #{code}: #{String.trim(out)}"}
    end
  rescue
    e -> {:error, "Failed to run psql: #{Exception.message(e)}"}
  end

  defp run_sql(%{adapter: :sqlite, target: path, runner: runner}, sql) do
    args = ["-readonly", "-header", "-column", path, sql]

    case runner.("sqlite3", args, stderr_to_stdout: true) do
      {out, 0} -> {:ok, String.trim(out)}
      {out, code} -> {:error, "sqlite3 exited with status #{code}: #{String.trim(out)}"}
    end
  rescue
    e -> {:error, "Failed to run sqlite3: #{Exception.message(e)}"}
  end

  defp parse_connection(url) when is_binary(url) do
    trimmed = String.trim(url)

    cond do
      trimmed == "" ->
        {:error, "Missing database url (set DATABASE_URL or secret:db.url)"}

      String.starts_with?(trimmed, "postgres://") or String.starts_with?(trimmed, "postgresql://") ->
        {:ok, :postgres, trimmed}

      String.starts_with?(trimmed, "sqlite://") ->
        path = trimmed |> String.trim_leading("sqlite://") |> Path.expand()
        {:ok, :sqlite, path}

      String.ends_with?(trimmed, ".db") or String.ends_with?(trimmed, ".sqlite") or
          String.ends_with?(trimmed, ".sqlite3") ->
        {:ok, :sqlite, Path.expand(trimmed)}

      true ->
        {:error,
         "Unsupported database URL '#{trimmed}' (expected postgres://... or sqlite:///path/to/file.sqlite3)"}
    end
  end

  defp parse_connection(_), do: {:error, "Missing database url"}

  defp validate_identifier(name) when is_binary(name) do
    trimmed = String.trim(name)

    if Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)?$/, trimmed) do
      {:ok, trimmed}
    else
      {:error, "Invalid table identifier '#{name}'"}
    end
  end

  defp validate_identifier(_), do: {:error, "Missing required parameter 'table'"}

  defp split_schema_table(name) do
    case String.split(name, ".", parts: 2) do
      [schema, table] -> {schema, table}
      [table] -> {"public", table}
    end
  end

  defp strip_comments_and_strings(sql) do
    sql
    |> String.replace(~r/--[^\n]*/, " ")
    |> String.replace(~r/\/\*.*?\*\//s, " ")
    |> String.replace(~r/'(?:''|[^'])*'/, "''")
  end

  defp default_runner(cmd, args, opts), do: System.cmd(cmd, args, opts)

  defp require_nonblank(args, key) do
    case Map.get(args, key) do
      val when is_binary(val) ->
        trimmed = String.trim(val)
        if trimmed == "", do: {:error, "Parameter '#{key}' cannot be empty"}, else: {:ok, trimmed}

      _ ->
        {:error, "Missing required parameter '#{key}'"}
    end
  end
end
