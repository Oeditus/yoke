defmodule Yoke.Integration.Tier3BuiltinsTest do
  use ExUnit.Case, async: true

  alias Yoke.Integration.Builtins.Database
  alias Yoke.Integration.Builtins.Hex
  alias Yoke.Json

  defp tool(mod, state, name), do: Enum.find(mod.tools(state), &(&1.name == name))

  describe "Database (read-only PostgreSQL / SQLite)" do
    test "validates read-only SQL and rejects mutating or multi-statement queries" do
      assert :ok = Database.validate_read_only_sql("SELECT * FROM users LIMIT 10;")
      assert :ok = Database.validate_read_only_sql("WITH cte AS (SELECT 1) SELECT * FROM cte")
      assert :ok = Database.validate_read_only_sql("-- comment\nSELECT 'DROP TABLE x' AS literal")

      assert {:error, _} = Database.validate_read_only_sql("DELETE FROM users")
      assert {:error, _} = Database.validate_read_only_sql("DROP TABLE users")
      assert {:error, _} = Database.validate_read_only_sql("INSERT INTO users VALUES (1)")
      assert {:error, _} = Database.validate_read_only_sql("UPDATE users SET admin = true")
      assert {:error, _} = Database.validate_read_only_sql("SELECT 1; DROP TABLE users")
    end

    test "PostgreSQL adapter wraps queries in READ ONLY transaction" do
      runner = fn "psql", args, _opts ->
        sql = List.last(args)
        assert String.starts_with?(sql, "BEGIN TRANSACTION READ ONLY;")
        assert String.ends_with?(sql, "ROLLBACK;")

        cond do
          sql =~ "information_schema.tables" -> {"public | users\n", 0}
          sql =~ "information_schema.columns" -> {"id | bigint | NO |\n", 0}
          sql =~ "EXPLAIN SELECT" -> {"Seq Scan on users\n", 0}
          true -> {"1\n", 0}
        end
      end

      {:ok, state} =
        Database.init(%{
          id: "db",
          credentials: %{"url" => "postgres://user:pass@localhost:5432/mydb"},
          options: %{"runner" => runner},
          cwd: "."
        })

      assert Enum.all?(Database.tools(state), &(&1.read_only == true))
      assert {:ok, msg} = Database.health_check(state)
      assert msg =~ "postgres"
      assert {:ok, tables} = tool(Database, state, "db_list_tables").execute.(%{})
      assert tables =~ "users"

      assert {:ok, cols} =
               tool(Database, state, "db_describe_table").execute.(%{"table" => "users"})

      assert cols =~ "bigint"

      assert {:ok, plan} =
               tool(Database, state, "db_explain_query").execute.(%{
                 "sql" => "SELECT * FROM users"
               })

      assert plan =~ "Seq Scan"

      assert {:error, err} =
               tool(Database, state, "db_describe_table").execute.(%{
                 "table" => "users; DROP TABLE x"
               })

      assert err =~ "Invalid table identifier"
    end

    test "SQLite adapter uses -readonly flag" do
      runner = fn "sqlite3", args, _opts ->
        assert "-readonly" in args
        {"users|table\n", 0}
      end

      {:ok, state} =
        Database.init(%{
          id: "db",
          credentials: %{"url" => "sqlite:///tmp/sample.sqlite3"},
          options: %{"runner" => runner},
          cwd: "."
        })

      assert {:ok, out} = tool(Database, state, "db_list_tables").execute.(%{})
      assert out =~ "users"
    end
  end

  describe "Hex.pm" do
    test "health_check, get_package, search_packages, get_release, and check_retirements" do
      plug = fn conn ->
        {status, body} =
          case conn.request_path do
            "/api/packages/req" ->
              {200,
               %{
                 "name" => "req",
                 "latest_version" => "0.7.5",
                 "latest_stable_version" => "0.7.5",
                 "retirements" => %{
                   "0.1.0" => %{"reason" => "deprecated", "message" => "Upgrade"}
                 }
               }}

            "/api/packages" ->
              {200,
               [
                 %{
                   "name" => "req",
                   "latest_version" => "0.7.5",
                   "meta" => %{"description" => "Batteries-included HTTP client"},
                   "docs_html_url" => "https://hexdocs.pm/req/",
                   "downloads" => %{"recent" => 100_000}
                 }
               ]}

            "/api/packages/req/releases/0.7.5" ->
              {200,
               %{
                 "version" => "0.7.5",
                 "requirements" => %{"finch" => %{"requirement" => "~> 0.17"}}
               }}
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, Json.encode!(body))
      end

      {:ok, state} =
        Hex.init(%{
          id: "hex",
          credentials: %{},
          options: %{"req_plug" => plug},
          cwd: "."
        })

      assert Enum.all?(Hex.tools(state), &(&1.read_only == true))
      assert {:ok, msg} = Hex.health_check(state)
      assert msg =~ "req 0.7.5"

      assert {:ok, pkg} = tool(Hex, state, "hex_get_package").execute.(%{"name" => "req"})
      assert pkg =~ "0.7.5"

      assert {:ok, search} =
               tool(Hex, state, "hex_search_packages").execute.(%{"query" => "http"})

      assert search =~ "Batteries-included HTTP client"

      assert {:ok, rel} =
               tool(Hex, state, "hex_get_release").execute.(%{
                 "name" => "req",
                 "version" => "0.7.5"
               })

      assert rel =~ "finch"

      assert {:ok, ret} =
               tool(Hex, state, "hex_check_retirements").execute.(%{
                 "name" => "req",
                 "version" => "0.1.0"
               })

      assert ret =~ "\"retired\": true"
      assert ret =~ "deprecated"
    end
  end
end
