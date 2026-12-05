# frozen_string_literal: true

require "test_helper"

class MCPClientSessionTest < ActiveSupport::TestCase
  def server(stateful: true, &reply)
    @sessions = 0
    stub_request(:post, "http://127.0.0.1:18191/mcp").to_return do |request|
      rpc = JSON.parse(request.body)
      case rpc.fetch("method")
      when "initialize"
        @sessions += 1
        { headers: (stateful ? { "Mcp-Session-Id" => "s#{@sessions}" } : {}), body: { id: rpc["id"], result: {} }.to_json }
      when "notifications/initialized"
        { status: 202, body: "" }
      else
        reply.call(rpc, request.headers["Mcp-Session-Id"])
      end
    end
    ActionAgent::MCPClient.new(url: "http://127.0.0.1:18191/mcp")
  end

  test "discovery establishes a new session after a 404" do
    client = server do |rpc, session|
      session == "s1" ? { status: 404 } : { body: { id: rpc["id"], result: { tools: [ { name: "lookup" } ] } }.to_json }
    end
    assert_equal [ "lookup" ], client.list_tools.pluck(:name)
    assert_equal [ "lookup" ], client.list_tools.pluck(:name)
    assert_equal 2, @sessions
  end

  test "discovery retries expiry only once, and does not retry an authentication failure" do
    client = server { { status: 404 } }
    assert_raises(ActionAgent::MCPClient::Error) { client.list_tools }
    assert_equal 2, @sessions
    client = server { { status: 401 } }
    assert_raises(ActionAgent::MCPClient::Error) { client.list_tools }
    assert_equal 1, @sessions
  end

  test "an expired tool call is not replayed, but the next request opens a new session" do
    calls = []
    client = server do |rpc, session|
      calls << [ rpc["method"], session ]
      rpc["method"] == "tools/call" ? { status: 404 } : { body: { result: { tools: [] } }.to_json }
    end
    assert_raises(ActionAgent::MCPClient::Error) { client.call_tool("write") }
    assert_empty client.list_tools
    assert_equal [ [ "tools/call", "s1" ], [ "tools/list", "s2" ] ], calls
  end

  test "simultaneous expired discoveries share their replacement handshake" do
    entered = Queue.new
    release = Queue.new
    client = server do |rpc, session|
      if session == "s1"
        entered << true
        release.pop
        { status: 404 }
      else
        { body: { id: rpc["id"], result: { tools: [] } }.to_json }
      end
    end
    callers = 2.times.map { Thread.new { client.list_tools } }
    Timeout.timeout(5) { 2.times { entered.pop } }
    2.times { release << true }
    assert_equal [ [], [] ], callers.map(&:value)
    assert_equal 2, @sessions
  ensure
    2.times { release << true }
    callers&.each(&:join)
  end

  test "stateless 404 and an ambiguous call timeout are not replayed" do
    client = server(stateful: false) { { status: 404 } }
    assert_raises(ActionAgent::MCPClient::Error) { client.list_tools }
    assert_equal 1, @sessions

    calls = 0
    client = server do
      calls += 1
      raise Net::ReadTimeout
    end
    assert_raises(ActionAgent::MCPClient::Error) { client.call_tool("write") }
    assert_equal 1, calls
    assert_equal 1, @sessions
  end
end
