require "test_helper"

class Angarium::DeliveryEndpointChangeTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  setup do
    @owner = Owner.create!(name: "Acme")
    @endpoint = Angarium::Endpoint.create!(
      owner: @owner, name: "e", url: "https://203.0.113.10/hook",
      signing_secret: "shh", subscribed_events: ["invoice.*"]
    )
    @event = Angarium::Event.create!(name: "invoice.paid", payload: {"id" => 1})
  end

  def create_delivery(**attributes)
    Angarium::Delivery.create!(event: @event, endpoint: @endpoint, **attributes)
  end

  # Reload the way DeliverJob does, so the endpoint is read fresh from the row.
  def deliver(delivery, client)
    Angarium::Delivery.find(delivery.id).deliver!(client: client)
  end

  def client(success: true)
    FakeAngariumClient.new(
      Angarium::Client::Result.new(success: success, code: success ? 200 : 500, body: "", duration: 0.0, headers: {})
    )
  end

  test "a URL change cancels a delivery queued for the old URL" do
    delivery = create_delivery
    @endpoint.update!(url: "https://203.0.113.11/hook")

    fake = client
    attempt = deliver(delivery, fake)

    refute fake.requested?
    assert delivery.reload.canceled?
    assert_nil delivery.next_attempt_at
    assert_equal "canceled: endpoint changed", attempt.error
  end

  test "a URL change cancels a retry waiting in backoff" do
    delivery = create_delivery
    Angarium.config.stub(:retry_schedule, [60]) { deliver(delivery, client(success: false)) }
    assert delivery.reload.pending?

    @endpoint.update!(url: "https://203.0.113.11/hook")
    fake = client
    travel 1.hour do
      deliver(delivery, fake)
    end

    refute fake.requested?
    assert delivery.reload.canceled?
  end

  test "a subscription change cancels deliveries created under the old one" do
    delivery = create_delivery
    @endpoint.update!(subscribed_events: ["user.*"])

    fake = client
    deliver(delivery, fake)

    refute fake.requested?
    assert delivery.reload.canceled?
  end

  test "a forced delivery is canceled too" do
    delivery = @endpoint.ping!
    @endpoint.update!(url: "https://203.0.113.11/hook")

    fake = client
    deliver(delivery, fake)

    refute fake.requested?
    assert delivery.reload.canceled?
  end

  test "a delivery held by a pause is canceled once the URL changes" do
    delivery = create_delivery
    @endpoint.pause!
    @endpoint.update!(url: "https://203.0.113.11/hook")
    @endpoint.enable!

    fake = client
    deliver(delivery, fake)

    refute fake.requested?
    assert delivery.reload.canceled?
  end

  test "changes that keep the same receiver and events do not cancel" do
    delivery = create_delivery
    @endpoint.update!(name: "renamed", custom_headers: {"Authorization" => "Bearer x"})
    @endpoint.update!(url: @endpoint.url, subscribed_events: ["invoice.*"])
    @endpoint.rotate_secret!
    @endpoint.pause!
    @endpoint.enable!

    fake = client
    deliver(delivery, fake)

    assert fake.requested?
    assert delivery.reload.succeeded?
    assert_equal 0, @endpoint.reload.generation
  end

  test "redeliver! sends a canceled delivery to the new URL" do
    delivery = create_delivery
    @endpoint.update!(url: "https://203.0.113.11/hook")
    deliver(delivery, client)
    assert delivery.reload.canceled?

    delivery.redeliver!
    fake = client
    deliver(delivery, fake)

    assert_equal "https://203.0.113.11/hook", fake.last.url
    assert delivery.reload.succeeded?
  end

  test "dispatch after a change stamps the current generation" do
    @endpoint.update!(url: "https://203.0.113.11/hook")

    event = Angarium.dispatch("invoice.paid", {id: 2}, owner: @owner)
    delivery = event.deliveries.sole
    fake = client
    deliver(delivery, fake)

    assert_equal 1, delivery.endpoint_generation
    assert fake.requested?
  end

  test "edits from stale copies each advance the generation" do
    stale = Angarium::Endpoint.find(@endpoint.id)
    @endpoint.update!(url: "https://203.0.113.11/hook")
    stale.update!(subscribed_events: ["user.*"])

    assert_equal 2, @endpoint.reload.generation
  end
end
