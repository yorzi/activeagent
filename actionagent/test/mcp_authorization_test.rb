# frozen_string_literal: true

require "test_helper"

# The agents-as-MCP facade, asked on whose behalf it is running.
#
# A key authenticates the request, so the facade already knows who is calling;
# what it never did was tell the run. Without that, an agent reached over MCP
# runs unattributed, and a host scope written correctly against Pundit
# answers "no tickets" to a caller who has plenty — a wrong answer wearing a
# right one's clothes.
class McpAuthorizationTest < ActionDispatch::IntegrationTest
  class HostPolicyDenied < StandardError; end
  class SubPolicyDenied < HostPolicyDenied; end
  class SpecificAgentDenied < StandardError; end

  class RestrictedAgent < ActiveAgent::Base
    denies_with SpecificAgentDenied
  end

  class OtherAgent < ActiveAgent::Base
  end

  class RecordTools
    def self.model = Struct.new(:name).new("Record")
    def self.tool_names = %w[find_records]
    def self.tool?(name) = tool_names.include?(name.to_s)

    def self.tool_definitions
      [ { name: "find_records", description: "Find records", parameters: { type: "object", properties: {}, required: [] } } ]
    end

    def self.call(name, actor: nil, **_arguments)
      raise HostPolicyDenied, "policy denied #{name}" if actor == :policy_denied
      raise RuntimeError, "unexpected crash" if actor == :boom

      { called: name, results: [] }
    end
  end

  def setup
    ActionAgent::Agent.delete_all
    ActionAgent::AgentRun.delete_all
    ActionAgent::ApiKey.delete_all
    @agent = ActionAgent::Agent.create!(
      name: "Records", slug: "records", provider: "mock", model: "mock", status: :active
    )
    @key = ActionAgent::ApiKey.create!(name: "Test key")
  end

  def teardown
    ActionAgent.agent_actor_resolver = nil
  end

  def rpc(method, params = {}, token: @key.token)
    post "/activeagents/mcp",
      params: { jsonrpc: "2.0", id: 1, method: method, params: params }.to_json,
      headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{token}" }
    JSON.parse(response.body)
  end

  def with_application_agent_denial(error_class)
    previous = ApplicationAgent.authorization_errors
    ApplicationAgent.denies_with error_class
    yield
  ensure
    ApplicationAgent.authorization_errors = previous
  end

  test "a tool call runs on behalf of the caller the host resolves" do
    resolved = @agent # any object; the engine never interprets one
    seen = nil
    ActionAgent.agent_actor_resolver = ->(_controller) { resolved }

    ActionAgent::AgentExecutionService.stub(:call, ->(_agent, run) {
      seen = run.actor
      { output: "done", metadata: {}, usage: {} }
    }) do
      rpc("tools/call", { name: "run_records", arguments: { message: "hello" } })
    end

    assert_response :success
    assert_equal resolved, seen, "the run should execute as the resolved caller"
  end

  test "with no resolver the key's own owner is the caller" do
    seen = :unset

    ActionAgent::AgentExecutionService.stub(:call, ->(_agent, run) {
      seen = run.actor
      { output: "done", metadata: {}, usage: {} }
    }) do
      rpc("tools/call", { name: "run_records", arguments: { message: "hello" } })
    end

    # This install configures no owner model, so the key owns nothing and the
    # run is unattributed — the safe direction. What matters is that it is
    # the key's identity that decides, not a default.
    assert_nil @key.owner
    assert_nil seen
  end

  test "a refusal answers as a JSON-RPC error rather than as an empty result" do
    ActionAgent::AgentExecutionService.stub(:call, ->(_agent, _run) {
      raise ActiveAgent::NotAuthorized.new(action: "run_records")
    }) do
      body = rpc("tools/call", { name: "run_records", arguments: { message: "hello" } })

      assert_response :success
      assert_equal(-32003, body.dig("error", "code"))
      assert_match(/not allowed/, body.dig("error", "message"))
      assert_nil body["result"], "a refused call has no result to read"
    end
  end

  test "a run that merely failed is still a tool result, not a refusal" do
    ActionAgent::AgentExecutionService.stub(:call, ->(_agent, _run) { raise "provider exploded" }) do
      body = rpc("tools/call", { name: "run_records", arguments: { message: "hello" } })

      assert_nil body["error"], "a broken run is reported to the model, not to the transport"
      assert_equal true, body.dig("result", "isError")
      assert_match(/provider exploded/, body.dig("result", "content", 0, "text"))
    end
  end

  test "a refusal the host declared on ApplicationAgent answers as a JSON-RPC error" do
    with_application_agent_denial(HostPolicyDenied) do
      ActionAgent::AgentExecutionService.stub(:call, ->(_agent, _run) { raise HostPolicyDenied, "host policy refused" }) do
        body = rpc("tools/call", { name: "run_records", arguments: { message: "hello" } })

        assert_response :success
        assert_equal(-32003, body.dig("error", "code"), body.inspect)
        assert_match(/host policy refused/, body.dig("error", "message"))
        assert_nil body["result"]
      end
    end
  end

  test "a subclass of a declared refusal answers as a JSON-RPC error" do
    with_application_agent_denial(HostPolicyDenied) do
      ActionAgent::AgentExecutionService.stub(:call, ->(_agent, _run) { raise SubPolicyDenied, "sub policy refused" }) do
        body = rpc("tools/call", { name: "run_records", arguments: { message: "hello" } })

        assert_response :success
        assert_equal(-32003, body.dig("error", "code"), body.inspect)
        assert_match(/sub policy refused/, body.dig("error", "message"))
        assert_nil body["result"]
      end
    end
  end

  test "a refusal declared on an agent's own class does not apply to other agents" do
    restricted = ActionAgent::Agent.create!(
      name: "Restricted", slug: "restricted", provider: "mock", model: "mock", status: :active,
      agent_class_name: RestrictedAgent.name
    )
    other = ActionAgent::Agent.create!(
      name: "Other", slug: "other", provider: "mock", model: "mock", status: :active,
      agent_class_name: OtherAgent.name
    )

    ActionAgent::AgentExecutionService.stub(:call, ->(_agent, _run) { raise SpecificAgentDenied, "specific refused" }) do
      refused = rpc("tools/call", { name: "run_#{restricted.slug}", arguments: { message: "hello" } })
      failed = rpc("tools/call", { name: "run_#{other.slug}", arguments: { message: "hello" } })

      assert_equal(-32003, refused.dig("error", "code"), refused.inspect)
      assert_nil refused["result"]
      assert_nil failed["error"]
      assert_equal true, failed.dig("result", "isError")
    end
  end

  test "a schema tool refusal the host declared on ApplicationAgent answers as a JSON-RPC error" do
    previous_tools = ActionAgent.schema_tools
    ActionAgent.schema_tools = [ RecordTools ]
    ActionAgent.agent_actor_resolver = ->(_controller) { :policy_denied }

    with_application_agent_denial(HostPolicyDenied) do
      body = rpc("tools/call", { name: "find_records", arguments: {} })

      assert_response :success
      assert_equal(-32003, body.dig("error", "code"), body.inspect)
      assert_match(/policy denied find_records/, body.dig("error", "message"))
      assert_nil body["result"]
    end
  ensure
    ActionAgent.schema_tools = previous_tools
  end

  test "a schema tool error nobody declared is still an internal error" do
    previous_tools = ActionAgent.schema_tools
    ActionAgent.schema_tools = [ RecordTools ]
    ActionAgent.agent_actor_resolver = ->(_controller) { :boom }

    body = rpc("tools/call", { name: "find_records", arguments: {} })

    assert_equal(-32000, body.dig("error", "code"), body.inspect)
    assert_equal "Internal error", body.dig("error", "message")
  ensure
    ActionAgent.schema_tools = previous_tools
  end

  test "an unauthenticated request never reaches an agent at all" do
    post "/activeagents/mcp",
      params: { jsonrpc: "2.0", id: 1, method: "tools/call" }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :unauthorized
  end
end
