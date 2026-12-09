defmodule ForemanServerWeb.Plugs.SeatRoleGateTest do
  @moduledoc """
  The `:seat` API role. `SeatRoleGate` holds only the body-independent rules (method and path);
  WHICH commands a seat may send is decided by `CommandGateway.dispatch_operator/3` for the
  `Caller` `CommandController` builds from the role. These tests cover both layers through the
  real endpoint and router, with a gateway wrapper that records every call and its result.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Plug.Conn
  import Phoenix.ConnTest

  alias ForemanServer.CommandGateway
  alias ForemanServer.EventStore, as: Store
  alias ForemanServerWeb.Plugs.SeatRoleGate

  @endpoint ForemanServerWeb.Endpoint
  @operator "seat-gate-operator-token"
  @seat "seat-gate-seat-token"

  # The real gateway, observed: the controller calls it exactly as in production and the test
  # sees the caller and the result.
  defmodule RecordingGateway do
    @moduledoc false
    def dispatch_operator(command, caller) do
      result = ForemanServer.CommandGateway.dispatch_operator(command, caller)

      send(
        Application.fetch_env!(:foreman_server, :seat_gate_probe_pid),
        {:gateway, command, caller, result}
      )

      result
    end
  end

  setup do
    keys = [:api_bearer_token, :api_seat_token, :api, :command_gateway_module]
    previous = for key <- keys, do: {key, Application.get_env(:foreman_server, key)}

    on_exit(fn ->
      for {key, value} <- previous do
        if is_nil(value),
          do: Application.delete_env(:foreman_server, key),
          else: Application.put_env(:foreman_server, key, value)
      end

      Application.delete_env(:foreman_server, :seat_gate_probe_pid)
    end)

    Application.put_env(:foreman_server, :api_bearer_token, @operator)
    Application.put_env(:foreman_server, :api_seat_token, @seat)
    Application.put_env(:foreman_server, :api, allow_insecure_local: false)
    Application.put_env(:foreman_server, :command_gateway_module, RecordingGateway)
    Application.put_env(:foreman_server, :seat_gate_probe_pid, self())
    :ok
  end

  defp as(token), do: build_conn() |> put_req_header("authorization", "Bearer #{token}")

  defp json_post(conn, path, body) when is_binary(body) do
    conn |> put_req_header("content-type", "application/json") |> post(path, body)
  end

  defp command(type, payload \\ %{"run_id" => "r1", "task_id" => "t1"}),
    do: %{"type" => type, "payload" => payload}

  defp unique_id(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp assert_role_forbidden(conn, type) do
    assert conn.status == 403

    assert Jason.decode!(conn.resp_body) == %{
             "error" => "role_forbidden",
             "role" => "seat",
             "type" => type
           }
  end

  describe "seat command audit log" do
    defp capture_command(token, type, payload) do
      capture_log([level: :info], fn ->
        conn =
          as(token)
          |> json_post(
            "/api/commands",
            Jason.encode!(%{
              "type" => type,
              "command_id" => "audit-cmd-1",
              "payload" => payload
            })
          )

        send(self(), {:status, conn.status})
      end)
    end

    test "a refused seat command is logged with type, ids and outcome, never the payload" do
      log =
        capture_command(@seat, "merge_approve", %{
          "run_id" => "r1",
          "note" => "payload-secret-prompt"
        })

      assert_received {:status, 403}
      assert log =~ "api seat command"
      assert log =~ ~s(type: "merge_approve")
      assert log =~ ~s(command_id: "audit-cmd-1")
      assert log =~ "outcome: :refused"
      refute log =~ "payload-secret-prompt"
    end

    test "an allowed seat command is logged as accepted or rejected, never as refused" do
      log = capture_command(@seat, "run.cancel", %{"run_id" => unique_id("audit-no-such-run")})

      assert log =~ ~s(type: "run.cancel")
      refute log =~ "outcome: :refused"
      assert log =~ ~r/outcome: :(accepted|rejected)/
    end

    test "an operator command leaves no seat audit line" do
      log = capture_command(@operator, "run.cancel", %{"run_id" => unique_id("audit-op")})

      refute log =~ "api seat command"
    end
  end

  describe "SeatRoleGate (method and path only)" do
    defp gate(method, path, role) do
      conn = Plug.Test.conn(method, path)
      conn = if role, do: assign(conn, :api_role, role), else: conn
      SeatRoleGate.call(conn, SeatRoleGate.init([]))
    end

    test "an operator is never gated" do
      for {method, path} <- [
            {:post, "/api/threads/x/stop"},
            {:put, "/api/projects/x/memory/y"},
            {:post, "/api/admin/workflows/install"},
            {:post, "/api/commands"}
          ] do
        refute gate(method, path, :operator).halted
      end
    end

    test "a seat may GET and HEAD anywhere and POST /api/commands" do
      for {method, path} <- [
            {:get, "/api/projects"},
            {:get, "/api/threads/x/transcript"},
            {:head, "/api/runs"},
            {:post, "/api/commands"}
          ] do
        refute gate(method, path, :seat).halted, "#{method} #{path}"
      end
    end

    test "the plug never reads a command type: any params reach the gateway's scope" do
      conn =
        Plug.Test.conn(:post, "/api/commands?type=merge_approve", %{"type" => "merge_approve"})
        |> assign(:api_role, :seat)
        |> SeatRoleGate.call([])

      refute conn.halted
    end

    test "a seat is refused every other write, with a null type" do
      for {method, path} <- [
            {:post, "/api/threads/x/stop"},
            {:post, "/api/admin/workflows/install"},
            {:put, "/api/projects/x/memory/y"},
            {:delete, "/api/projects/x/memory/y"},
            {:post, "/api/commands/extra"},
            {:put, "/api/commands"},
            {:post, "/api/project-adoptions"}
          ] do
        conn = gate(method, path, :seat)
        assert conn.halted, "#{method} #{path}"
        assert_role_forbidden(conn, nil)
      end
    end

    test "an absent or unknown role is refused, even for a GET" do
      for role <- [nil, :admin, "operator"] do
        conn = gate(:get, "/api/projects", role)
        assert conn.halted
        assert conn.status == 403
      end
    end
  end

  describe "seat through the real router and gateway" do
    test "GET on /api routes passes" do
      conn = as(@seat) |> get("/api/projects")
      refute conn.status in [401, 403]
    end

    test "operator-only commands are refused 403 by the gateway and nothing is dispatched" do
      for type <-
            ~w(merge_approve run.pr.merge run.pr.waive_evidence run.pr.create run.reset task.update) do
        conn = json_post(as(@seat), "/api/commands", Jason.encode!(command(type)))

        assert_role_forbidden(conn, type)
        assert_received {:gateway, %{type: ^type}, %CommandGateway.Caller{role: :seat}, result}
        assert result == {:error, {:operator_only, type}}
      end
    end

    test "a refused command appends nothing, the operator's identical command does" do
      project_id = unique_id("gate-proj")
      stream = "project:#{project_id}"

      body =
        Jason.encode!(
          command("project.register", %{"project_id" => project_id, "path" => System.tmp_dir!()})
        )

      conn = json_post(as(@seat), "/api/commands", body)
      assert_role_forbidden(conn, "project.register")
      assert {:error, :stream_not_found} = Store.read_stream_forward(stream, 0, 10)

      conn = json_post(as(@operator), "/api/commands", body)
      assert conn.status == 201
      assert {:ok, [_ | _]} = Store.read_stream_forward(stream, 0, 10)
    end

    test "every seat-allowed type reaches the gateway and is not refused for its role" do
      for type <- CommandGateway.seat_command_types() do
        conn = json_post(as(@seat), "/api/commands", Jason.encode!(command(type)))

        refute conn.status in [401, 403], "#{type}: #{conn.resp_body}"
        assert_received {:gateway, %{type: ^type}, %CommandGateway.Caller{role: :seat}, result}
        refute match?({:error, {:operator_only, _}}, result)
      end
    end

    test "task.create with auto_approve is refused: the approval is operator-only" do
      body =
        Jason.encode!(
          command("task.create", %{
            "task_id" => unique_id("t"),
            "project_id" => "p",
            "auto_approve" => true
          })
        )

      conn = json_post(as(@seat), "/api/commands", body)

      assert_role_forbidden(conn, "task.approve")
    end

    test "?token= with the seat token is not a credential at all" do
      for conn <- [
            get(build_conn(), "/api/projects?token=#{@seat}"),
            json_post(
              build_conn(),
              "/api/commands?token=#{@seat}",
              Jason.encode!(command("run.cancel"))
            )
          ] do
        assert conn.status == 401
        assert Jason.decode!(conn.resp_body) == %{"error" => "unauthorized"}
      end

      refute_received {:gateway, _, _, _}
    end

    test "a missing, null, empty or non-string type never reaches the gateway" do
      for body <- [
            %{"payload" => %{}},
            %{"type" => nil},
            %{"type" => ""},
            %{"type" => 5},
            %{"type" => ["run.cancel"]},
            %{"type" => %{"a" => 1}}
          ] do
        conn = json_post(as(@seat), "/api/commands", Jason.encode!(body))

        assert conn.status == 400, inspect(body)
        refute_received {:gateway, _, _, _}
      end
    end

    test "a non-map JSON body never reaches the gateway" do
      for body <- ["[1,2]", ~s(["run.cancel"]), "[]"] do
        conn = json_post(as(@seat), "/api/commands", body)

        assert conn.status == 400
        refute_received {:gateway, _, _, _}
      end
    end

    test "an unknown type or one with stray whitespace or case never reaches the gateway" do
      for type <- ["no.such.command", " run.cancel", "Run.Cancel", "run.cancel "] do
        conn = json_post(as(@seat), "/api/commands", Jason.encode!(command(type)))

        assert conn.status in [400, 403], type
        refute_received {:gateway, _, _, _}
      end
    end

    test "a type only in the query string is the type the controller and gateway act on" do
      conn =
        json_post(
          as(@seat),
          "/api/commands?type=merge_approve",
          Jason.encode!(%{"payload" => %{"run_id" => "r1"}})
        )

      assert_role_forbidden(conn, "merge_approve")
      assert_received {:gateway, %{type: "merge_approve"}, _caller, {:error, {:operator_only, _}}}
    end

    test "colliding query and body types: a seat never gets merge_approve dispatched" do
      for {query, body} <- [{"run.cancel", "merge_approve"}, {"merge_approve", "run.cancel"}] do
        conn =
          json_post(as(@seat), "/api/commands?type=#{query}", Jason.encode!(command(body)))

        assert_received {:gateway, %{type: dispatched}, _caller, result}

        if conn.status == 403 do
          assert result == {:error, {:operator_only, dispatched}}
        else
          assert dispatched in CommandGateway.seat_command_types()
        end

        refute dispatched == "merge_approve" and not match?({:error, {:operator_only, _}}, result)
        refute_received {:gateway, _, _, _}
      end
    end

    test "non-command writes are refused before the controller" do
      for conn <- [
            json_post(as(@seat), "/api/threads/x/stop", "{}"),
            json_post(as(@seat), "/api/admin/workflows/install", "{}"),
            as(@seat)
            |> put_req_header("content-type", "application/json")
            |> put("/api/projects/x/memory/y", "{}")
          ] do
        assert_role_forbidden(conn, nil)
      end

      refute_received {:gateway, _, _, _}
    end

    test "every non-GET /api route other than POST /api/commands is refused for a seat" do
      writes =
        ForemanServerWeb.Router.__routes__()
        |> Enum.filter(fn route ->
          String.starts_with?(route.path, "/api/") and route.verb not in [:get, :head] and
            route.path != "/api/commands"
        end)

      assert length(writes) > 10

      for route <- writes do
        path =
          route.path |> String.replace(~r{:[a-z_]+}, "x") |> String.replace(~r{\*[a-z_]+}, "x")

        conn =
          as(@seat)
          |> put_req_header("content-type", "application/json")
          |> dispatch(@endpoint, route.verb, path, "{}")

        assert_role_forbidden(conn, nil)
      end
    end

    test "a seat is refused before a library upload body is parsed" do
      conn =
        as(@seat)
        |> put_req_header("content-type", "multipart/form-data; boundary=x")
        |> post("/api/projects/p1/library", "--x--")

      assert_role_forbidden(conn, nil)
    end
  end

  describe "operator through the same setup" do
    test "merge_approve, run.pr.merge and run.pr.waive_evidence reach the gateway as the operator" do
      for type <- ~w(merge_approve run.pr.merge run.pr.waive_evidence) do
        conn = json_post(as(@operator), "/api/commands", Jason.encode!(command(type)))

        refute conn.status in [401, 403], "#{type}: #{conn.resp_body}"

        assert_received {:gateway, %{type: ^type}, %CommandGateway.Caller{role: :operator},
                         result}

        refute match?({:error, {:operator_only, _}}, result)
      end
    end

    test "?token= with the operator token still works" do
      conn =
        json_post(
          build_conn(),
          "/api/commands?token=#{@operator}",
          Jason.encode!(command("merge_approve"))
        )

      refute conn.status in [401, 403]

      assert_received {:gateway, %{type: "merge_approve"},
                       %CommandGateway.Caller{role: :operator}, _}
    end
  end

  describe "CommandController with no resolved role" do
    test "is refused and never reaches the gateway (there is no default caller)" do
      params = command("run.cancel")

      conn =
        Plug.Test.conn(:post, "/api/commands", params)
        |> ForemanServerWeb.CommandController.create(params)

      assert conn.status == 403

      assert Jason.decode!(conn.resp_body) ==
               %{"error" => "role_forbidden", "role" => nil, "type" => "run.cancel"}

      refute_received {:gateway, _, _, _}
    end

    test "an unknown role is refused too" do
      params = command("merge_approve")

      conn =
        Plug.Test.conn(:post, "/api/commands", params)
        |> assign(:api_role, :admin)
        |> ForemanServerWeb.CommandController.create(params)

      assert conn.status == 403
      refute_received {:gateway, _, _, _}
    end
  end

  describe "authentication is unchanged" do
    test "wrong token is the plain 401 and never reaches the gateway" do
      conn = json_post(as("wrong"), "/api/commands", Jason.encode!(command("run.cancel")))

      assert conn.status == 401
      assert Jason.decode!(conn.resp_body) == %{"error" => "unauthorized"}
      refute_received {:gateway, _, _, _}
    end

    test "with no seat token configured the seat token authenticates nobody" do
      Application.delete_env(:foreman_server, :api_seat_token)

      conn = get(as(@seat), "/api/projects")

      assert conn.status == 401
      assert Jason.decode!(conn.resp_body) == %{"error" => "unauthorized"}
    end
  end
end
