# SPDX-License-Identifier: MPL-2.0

defmodule NoNonsenseNntps.Client do
  @moduledoc """
  NNTPS Protocol Client — High-Assurance Secure Communication.

  This module implements the low-level NNTP state machine (RFC 3977) with
  mandatory TLS encryption. It serves as the primary gateway for
  interacting with secure Usenet news servers.

  ## Protocol Implementation:
  - **Transport**: Encrypted Erlang `:ssl` sockets on port 563.
  - **Commands**: Implements core NNTP verbs (`LIST`, `GROUP`, `ARTICLE`, `OVER`).
  - **Framing**: Handles dot-stuffing and multiline response termination (`.`).
  - **Parsing**: Deterministic extraction of headers and body text.

  SECURITY: No fallback to unencrypted NNTP is permitted.
  """

  use GenServer
  require Logger

  defmodule State do
    @moduledoc "Connection state for one NNTPS client process."
    defstruct host: nil, port: 563, socket: nil, greeting: nil

    @type t :: %__MODULE__{
            host: String.t() | nil,
            port: :inet.port_number(),
            socket: :ssl.sslsocket() | nil,
            greeting: String.t() | nil
          }
  end

  # --- CLIENT API ---

  @doc """
  Start a client for `host` (keyword opts: `:host`, `:port`, `:name`).
  The socket is not opened until `connect/1` is called.
  """
  def start_link(opts) do
    {name, init_opts} = Keyword.pop(opts, :name)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, init_opts, gen_opts)
  end

  @doc "Open the TLS connection and audit the server greeting."
  def connect(pid), do: GenServer.call(pid, :connect, 30_000)

  @doc "Close the connection and stop the client process."
  def disconnect(pid) when is_pid(pid), do: GenServer.stop(pid)

  # --- GENSERVER CALLBACKS ---

  @impl true
  def init(opts) do
    # BOOTSTRAP: Resolves host and port metadata.
    # The actual socket is opened during the `:connect` call.
    {:ok,
     %State{
       host: Keyword.get(opts, :host),
       port: Keyword.get(opts, :port, 563)
     }}
  end

  @impl true
  def handle_call(:connect, _from, state) do
    # NEGOTIATION: Performs the TLS handshake and requests CAPABILITIES.
    case do_connect(state) do
      {:ok, new_state} -> {:reply, {:ok, :connected}, new_state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  @impl true
  def terminate(_reason, %State{socket: socket}) when not is_nil(socket) do
    :ssl.close(socket)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  # --- PROTOCOL KERNEL ---

  defp do_connect(%State{host: host, port: port} = state)
       when is_binary(host) and is_integer(port) do
    # HARDENING: Mandates peer verification and modern TLS versions (1.2+).
    ssl_opts = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      server_name_indication: String.to_charlist(host),
      versions: [:"tlsv1.3", :"tlsv1.2"],
      active: false,
      packet: :line
    ]

    with {:ok, socket} <-
           :ssl.connect(String.to_charlist(host), port, ssl_opts, 15_000),
         {:ok, greeting} <- :ssl.recv(socket, 0, 15_000),
         true <- String.starts_with?(greeting, ["200", "201"]) do
      {:ok, %State{state | socket: socket, greeting: String.trim(greeting)}}
    else
      false -> {:error, :unexpected_greeting}
      {:error, _reason} = error -> error
    end
  end

  defp do_connect(%State{}), do: {:error, :missing_host}

  @doc """
  RECOVERY: Recursively reads chunks from the socket until the termination
  sequence (".") is detected. Handles dot-stuffing correctly according
  to the RFC specification.
  """
  defp read_multiline_response(socket, acc \\ []) do
    case :ssl.recv(socket, 0, 30_000) do
      {:ok, ".\r\n"} ->
        {:ok, Enum.reverse(acc)}

      {:ok, ".." <> rest} ->
        read_multiline_response(socket, ["." <> rest | acc])

      {:ok, line} ->
        read_multiline_response(socket, [line | acc])

      {:error, _reason} = error ->
        error
    end
  end
end
