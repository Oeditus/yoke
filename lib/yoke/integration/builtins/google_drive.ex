defmodule Yoke.Integration.Builtins.GoogleDrive do
  @moduledoc """
  Built-in Google Drive API v3 integration for Yoke.

  Supports three authentication methods:

    1. **OAuth2** (`client_id` + `client_secret` + `/integrations auth gdrive`
       or a `refresh_token`) — tokens are cached and auto-refreshed via
       `Yoke.Integration.OAuth`.
    2. **Direct Access Token** (`access_token` or `GOOGLE_DRIVE_ACCESS_TOKEN`).
    3. **Google Service Account JSON** (`service_account_json` path or
       `GOOGLE_APPLICATION_CREDENTIALS`) — exchanges a locally-signed RS256 JWT
       using Erlang `:public_key` with zero external dependencies.
  """

  @behaviour Yoke.Integration.Behaviour

  alias Yoke.Config
  alias Yoke.Integration.Credentials
  alias Yoke.Integration.OAuth
  alias Yoke.Json

  @default_base_url "https://www.googleapis.com"
  @default_authorize_url "https://accounts.google.com/o/oauth2/v2/auth"
  @default_token_url "https://oauth2.googleapis.com/token"
  @default_scopes ["https://www.googleapis.com/auth/drive"]

  @google_export_mimes %{
    "application/vnd.google-apps.document" => "text/plain",
    "application/vnd.google-apps.spreadsheet" => "text/csv",
    "application/vnd.google-apps.presentation" => "text/plain"
  }

  @impl true
  def id, do: "gdrive"

  @impl true
  def description, do: "Google Drive API v3 integration (search, list, read/export docs, upload)"

  @impl true
  def config_schema do
    %{
      credentials: [
        %{
          key: "client_id",
          env: "GOOGLE_DRIVE_CLIENT_ID",
          secret: false,
          required: false,
          doc: "OAuth2 Client ID (for `/integrations auth gdrive`)"
        },
        %{
          key: "client_secret",
          env: "GOOGLE_DRIVE_CLIENT_SECRET",
          secret: true,
          required: false,
          doc: "OAuth2 Client Secret"
        },
        %{
          key: "refresh_token",
          env: "GOOGLE_DRIVE_REFRESH_TOKEN",
          secret: true,
          required: false,
          doc: "Optional OAuth2 Refresh Token"
        },
        %{
          key: "access_token",
          env: "GOOGLE_DRIVE_ACCESS_TOKEN",
          secret: true,
          required: false,
          doc: "Optional direct Bearer Access Token"
        },
        %{
          key: "service_account_json",
          env: "GOOGLE_APPLICATION_CREDENTIALS",
          secret: true,
          required: false,
          doc: "Optional Google Service Account JSON path or raw JSON"
        }
      ],
      options: [
        %{
          key: "default_folder_id",
          default: "root",
          doc: "Default Google Drive folder ID for listing/uploads"
        },
        %{
          key: "base_url",
          default: @default_base_url,
          doc: "Google APIs base URL"
        },
        %{
          key: "token_url",
          default: @default_token_url,
          doc: "OAuth2 token endpoint URL"
        },
        %{
          key: "scopes",
          default: @default_scopes,
          doc: "OAuth2 scopes"
        }
      ]
    }
  end

  @impl true
  def init(%{credentials: creds, options: opts}) do
    state = %{
      credentials: creds,
      base_url: Map.get(opts, "base_url") || @default_base_url,
      token_url: Map.get(opts, "token_url") || @default_token_url,
      scopes: Map.get(opts, "scopes") || @default_scopes,
      default_folder_id: Map.get(opts, "default_folder_id") || "root",
      req_plug: Map.get(opts, "req_plug")
    }

    if has_any_auth_source?(state) do
      {:ok, state}
    else
      {:error,
       "No Google Drive credentials found. Set GOOGLE_DRIVE_ACCESS_TOKEN, GOOGLE_APPLICATION_CREDENTIALS, or configure OAuth client_id/client_secret and run `/integrations auth gdrive`."}
    end
  end

  @doc """
  Runs interactive OAuth2 loopback authorization for Google Drive using the
  configured `client_id` and `client_secret` (from config, credentials store,
  or `GOOGLE_DRIVE_CLIENT_ID` / `GOOGLE_DRIVE_CLIENT_SECRET`).
  """
  @spec authorize(String.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def authorize(cwd \\ ".", opts \\ []) do
    cfg = Config.load_config(cwd)
    entry = get_in(cfg, ["integrations", "gdrive"]) || %{}

    case Credentials.resolve_for_schema("gdrive", config_schema(), entry, cwd) do
      {:ok, %{credentials: creds, options: int_opts}} ->
        client_id = Map.get(creds, "client_id")
        client_secret = Map.get(creds, "client_secret")

        if nonblank?(client_id) do
          oauth_opts = [
            authorize_url: @default_authorize_url,
            token_url: Map.get(int_opts, "token_url") || @default_token_url,
            client_id: client_id,
            client_secret: client_secret,
            scopes: Map.get(int_opts, "scopes") || @default_scopes,
            io_fn: Keyword.get(opts, :io_fn, &IO.puts/1),
            open_browser: Keyword.get(opts, :open_browser, true),
            on_url: Keyword.get(opts, :on_url),
            req_plug: Keyword.get(opts, :req_plug)
          ]

          case OAuth.authorize_loopback("gdrive", oauth_opts) do
            {:ok, _tokens} ->
              {:ok, "Google Drive OAuth authorization succeeded and tokens were saved."}

            {:error, reason} ->
              {:error, reason}
          end
        else
          {:error,
           "Missing Google Drive OAuth `client_id`. Set GOOGLE_DRIVE_CLIENT_ID or run `/integrations add gdrive` first."}
        end

      {:error, errs} ->
        {:error, Enum.join(errs, "; ")}
    end
  end

  @impl true
  def health_check(state) do
    case drive_request(state, :get, "/drive/v3/about", params: [fields: "user"]) do
      {:ok, %{"user" => %{"displayName" => name, "emailAddress" => email}}} ->
        {:ok, "Authenticated to Google Drive as #{name} (#{email})"}

      {:ok, %{"user" => %{"emailAddress" => email}}} ->
        {:ok, "Authenticated to Google Drive as #{email}"}

      {:ok, _} ->
        {:ok, "Authenticated to Google Drive"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def tools(state) do
    [
      %{
        name: "gdrive_search",
        description:
          "Search Google Drive files and folders by query string (`q`) or file name substring (`name`).",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            query: %{
              type: "string",
              description:
                "Raw Google Drive API v3 query string (e.g. \"mimeType='application/pdf'\")"
            },
            name: %{
              type: "string",
              description: "Simple substring match against file name (ignored if `query` is set)"
            },
            folder_id: %{
              type: "string",
              description: "Optional parent folder ID to restrict search"
            },
            page_size: %{
              type: "integer",
              description: "Maximum number of results (default: 20)"
            }
          },
          required: []
        },
        execute: fn args -> exec_search(state, args) end
      },
      %{
        name: "gdrive_list_folder",
        description: "List files and subfolders inside a Google Drive folder.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            folder_id: %{
              type: "string",
              description:
                "Google Drive folder ID (defaults to configured default_folder_id or 'root')"
            },
            page_size: %{
              type: "integer",
              description: "Maximum number of items to return (default: 50)"
            }
          },
          required: []
        },
        execute: fn args -> exec_list_folder(state, args) end
      },
      %{
        name: "gdrive_get_file_metadata",
        description:
          "Fetch metadata (name, mimeType, size, modifiedTime, webViewLink) for a Google Drive file.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            file_id: %{type: "string", description: "Google Drive file ID"}
          },
          required: ["file_id"]
        },
        execute: fn args -> exec_get_metadata(state, args) end
      },
      %{
        name: "gdrive_read_file",
        description:
          "Read text content of a Google Drive file. Automatically exports Google Docs/Sheets/Slides to plain text or CSV.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            file_id: %{type: "string", description: "Google Drive file ID"},
            export_mime_type: %{
              type: "string",
              description: "Optional override MIME type when exporting Google Workspace files"
            }
          },
          required: ["file_id"]
        },
        execute: fn args -> exec_read_file(state, args) end
      },
      %{
        name: "gdrive_upload_file",
        description: "Create and upload a new file to Google Drive.",
        read_only: false,
        parameters: %{
          type: "object",
          properties: %{
            name: %{type: "string", description: "File name in Google Drive"},
            content: %{type: "string", description: "File contents to upload"},
            mime_type: %{
              type: "string",
              description: "MIME type of the uploaded content (default: text/plain)"
            },
            folder_id: %{
              type: "string",
              description: "Optional destination folder ID (defaults to default_folder_id)"
            }
          },
          required: ["name", "content"]
        },
        execute: fn args -> exec_upload_file(state, args) end
      }
    ]
  end

  # ---------------------------------------------------------------------
  # Tool executors
  # ---------------------------------------------------------------------

  defp exec_search(state, args) do
    q = build_search_query(args)
    page_size = Map.get(args, "page_size", 20)

    params =
      [
        pageSize: page_size,
        fields: "files(id,name,mimeType,modifiedTime,size,webViewLink,parents)"
      ]
      |> then(fn p -> if q != "", do: Keyword.put(p, :q, q), else: p end)

    case drive_request(state, :get, "/drive/v3/files", params: params) do
      {:ok, body} -> encode_result(body)
      {:error, reason} -> {:error, reason}
    end
  end

  defp exec_list_folder(state, args) do
    folder_id = nonblank_or(Map.get(args, "folder_id"), state.default_folder_id)
    page_size = Map.get(args, "page_size", 50)
    q = "'#{escape_query(folder_id)}' in parents and trashed = false"

    params = [
      q: q,
      pageSize: page_size,
      fields: "files(id,name,mimeType,modifiedTime,size,webViewLink)"
    ]

    case drive_request(state, :get, "/drive/v3/files", params: params) do
      {:ok, body} -> encode_result(body)
      {:error, reason} -> {:error, reason}
    end
  end

  defp exec_get_metadata(state, args) do
    with {:ok, file_id} <- require_string(args, "file_id") do
      params = [fields: "id,name,mimeType,modifiedTime,size,webViewLink,parents,owners"]

      case drive_request(state, :get, "/drive/v3/files/#{file_id}", params: params) do
        {:ok, body} -> encode_result(body)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp exec_read_file(state, args) do
    with {:ok, file_id} <- require_string(args, "file_id"),
         {:ok, meta} <-
           drive_request(state, :get, "/drive/v3/files/#{file_id}",
             params: [fields: "id,name,mimeType"]
           ) do
      mime = Map.get(meta, "mimeType", "")
      export_mime = Map.get(args, "export_mime_type") || Map.get(@google_export_mimes, mime)

      if is_binary(export_mime) and export_mime != "" do
        case drive_request(state, :get, "/drive/v3/files/#{file_id}/export",
               params: [mimeType: export_mime],
               decode_body: false
             ) do
          {:ok, body} -> {:ok, to_string(body)}
          {:error, reason} -> {:error, reason}
        end
      else
        case drive_request(state, :get, "/drive/v3/files/#{file_id}",
               params: [alt: "media"],
               decode_body: false
             ) do
          {:ok, body} -> {:ok, to_string(body)}
          {:error, reason} -> {:error, reason}
        end
      end
    end
  end

  defp exec_upload_file(state, args) do
    with {:ok, name} <- require_string(args, "name"),
         {:ok, content} <- require_content(args) do
      mime_type = nonblank_or(Map.get(args, "mime_type"), "text/plain")
      folder_id = Map.get(args, "folder_id") || state.default_folder_id

      metadata =
        %{"name" => name, "mimeType" => mime_type}
        |> then(fn m ->
          if nonblank?(folder_id) and folder_id != "root",
            do: Map.put(m, "parents", [folder_id]),
            else: m
        end)

      boundary = "yoke_gdrive_#{System.unique_integer([:positive])}"

      multipart_body =
        "--#{boundary}\r\n" <>
          "Content-Type: application/json; charset=UTF-8\r\n\r\n" <>
          Json.encode!(metadata) <>
          "\r\n--#{boundary}\r\n" <>
          "Content-Type: #{mime_type}\r\n\r\n" <>
          content <>
          "\r\n--#{boundary}--"

      case drive_request(state, :post, "/upload/drive/v3/files",
             params: [uploadType: "multipart", fields: "id,name,mimeType,webViewLink"],
             headers: [{"content-type", "multipart/related; boundary=#{boundary}"}],
             body: multipart_body
           ) do
        {:ok, body} -> encode_result(body)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # ---------------------------------------------------------------------
  # Authentication & HTTP helpers
  # ---------------------------------------------------------------------

  defp has_any_auth_source?(state) do
    creds = state.credentials

    nonblank?(Map.get(creds, "access_token")) or
      nonblank?(Map.get(creds, "service_account_json")) or
      (nonblank?(Map.get(creds, "client_id")) and nonblank?(Map.get(creds, "refresh_token"))) or
      match?({:ok, _}, OAuth.load_tokens("gdrive"))
  end

  defp resolve_bearer_token(state) do
    creds = state.credentials

    cond do
      nonblank?(Map.get(creds, "access_token")) ->
        token = String.trim(creds["access_token"])
        Credentials.register_secret(token)
        {:ok, token}

      nonblank?(Map.get(creds, "service_account_json")) ->
        exchange_service_account_token(creds["service_account_json"], state)

      true ->
        OAuth.get_valid_access_token("gdrive",
          token_url: state.token_url,
          client_id: Map.get(creds, "client_id"),
          client_secret: Map.get(creds, "client_secret"),
          refresh_token: Map.get(creds, "refresh_token"),
          req_plug: state.req_plug
        )
    end
  end

  defp exchange_service_account_token(sa_source, state) do
    with {:ok, sa} <- decode_service_account(sa_source),
         {:ok, assertion} <- build_service_account_jwt(sa, state.scopes, state.token_url) do
      req_opts =
        [
          url: state.token_url,
          form: [
            grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
            assertion: assertion
          ],
          retry: false
        ]
        |> maybe_put_kw(:plug, state.req_plug)

      case Req.post(req_opts) do
        {:ok, %Req.Response{status: status, body: %{"access_token" => token}}}
        when status in 200..299 ->
          Credentials.register_secret(token)
          {:ok, token}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error,
           "Google Service Account token exchange failed (HTTP #{status}): #{inspect(body)}"}

        {:error, exception} ->
          {:error, "Google Service Account request failed: #{Exception.message(exception)}"}
      end
    end
  end

  defp decode_service_account(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    json_text =
      if String.starts_with?(trimmed, "{") do
        {:ok, trimmed}
      else
        case File.read(Path.expand(trimmed)) do
          {:ok, content} ->
            {:ok, content}

          {:error, reason} ->
            {:error, "Could not read service account file #{trimmed}: #{inspect(reason)}"}
        end
      end

    with {:ok, text} <- json_text,
         {:ok, %{"client_email" => _, "private_key" => _} = sa} <- Json.decode(text) do
      {:ok, sa}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      _ -> {:error, "Invalid Google Service Account JSON (expected client_email and private_key)"}
    end
  end

  defp build_service_account_jwt(sa, scopes, token_url) do
    now = System.system_time(:second)
    header = %{"alg" => "RS256", "typ" => "JWT"}

    claims = %{
      "iss" => sa["client_email"],
      "scope" => Enum.join(List.wrap(scopes), " "),
      "aud" => token_url,
      "iat" => now,
      "exp" => now + 3600
    }

    signing_input =
      Base.url_encode64(Json.encode!(header), padding: false) <>
        "." <> Base.url_encode64(Json.encode!(claims), padding: false)

    case :public_key.pem_decode(sa["private_key"]) do
      [pem_entry | _] ->
        priv_key = :public_key.pem_entry_decode(pem_entry)
        sig = :public_key.sign(signing_input, :sha256, priv_key)
        {:ok, signing_input <> "." <> Base.url_encode64(sig, padding: false)}

      _ ->
        {:error, "Could not decode PEM private_key in Google Service Account JSON"}
    end
  rescue
    e -> {:error, "Failed to sign Service Account JWT: #{Exception.message(e)}"}
  end

  defp drive_request(state, method, path, opts) do
    with {:ok, token} <- resolve_bearer_token(state) do
      extra_headers = Keyword.get(opts, :headers, [])
      headers = [{"authorization", "Bearer #{token}"} | extra_headers]

      req_opts =
        [
          method: method,
          base_url: state.base_url,
          url: path,
          headers: headers,
          retry: false
        ]
        |> Keyword.merge(Keyword.delete(opts, :headers))
        |> maybe_put_kw(:plug, state.req_plug)

      case Req.request(req_opts) do
        {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
          {:ok, body}

        {:ok, %Req.Response{status: status, body: %{"error" => %{"message" => msg}}}} ->
          {:error, "Google Drive API error (HTTP #{status}): #{msg}"}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, "Google Drive API error (HTTP #{status}): #{inspect(body)}"}

        {:error, exception} ->
          {:error, "Google Drive request failed: #{Exception.message(exception)}"}
      end
    end
  end

  defp build_search_query(args) do
    clauses =
      cond do
        nonblank?(Map.get(args, "query")) ->
          [String.trim(args["query"])]

        nonblank?(Map.get(args, "name")) ->
          ["name contains '#{escape_query(args["name"])}'", "trashed = false"]

        true ->
          ["trashed = false"]
      end

    clauses =
      case Map.get(args, "folder_id") do
        fid when is_binary(fid) and fid != "" ->
          clauses ++ ["'#{escape_query(fid)}' in parents"]

        _ ->
          clauses
      end

    Enum.join(clauses, " and ")
  end

  defp escape_query(str), do: String.replace(to_string(str), "'", "\\'")

  defp require_string(args, key) do
    case Map.get(args, key) do
      val when is_binary(val) ->
        trimmed = String.trim(val)
        if trimmed == "", do: {:error, "Parameter '#{key}' cannot be empty"}, else: {:ok, trimmed}

      _ ->
        {:error, "Missing required parameter '#{key}'"}
    end
  end

  defp require_content(args) do
    case Map.get(args, "content") do
      val when is_binary(val) -> {:ok, val}
      _ -> {:error, "Missing required parameter 'content'"}
    end
  end

  defp encode_result(body) when is_map(body) or is_list(body) do
    case Json.encode(body, pretty: true) do
      {:ok, json} -> {:ok, json}
      {:error, _} -> {:ok, inspect(body, pretty: true)}
    end
  end

  defp encode_result(other), do: {:ok, to_string(other)}

  defp nonblank?(val) when is_binary(val), do: String.trim(val) != ""
  defp nonblank?(_), do: false

  defp nonblank_or(val, fallback), do: if(nonblank?(val), do: String.trim(val), else: fallback)

  defp maybe_put_kw(kw, _k, nil), do: kw
  defp maybe_put_kw(kw, k, v), do: Keyword.put(kw, k, v)
end
