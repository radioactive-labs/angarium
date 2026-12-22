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
    assert_equal "canceled: endpoint URL changed", attempt.error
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

  test "removing the event from the subscription cancels the delivery" do
    delivery = create_delivery
    @endpoint.update!(subscribed_events: ["user.*"])

    fake = client
    attempt = deliver(delivery, fake)

    refute fake.requested?
    assert delivery.reload.canceled?
    assert_equal "canceled: endpoint no longer subscribes to this event", attempt.error
    assert_equal 0, @endpoint.reload.generation
  end

  test "adding or reordering events keeps a retry in backoff" do
    delivery = create_delivery
    Angarium.config.stub(:retry_schedule, [60]) { deliver(delivery, client(success: false)) }

    @endpoint.update!(subscribed_events: ["invoice.*", "invoice.refunded"])
    @endpoint.update!(subscribed_events: ["invoice.refunded", "invoice.*"])
    fake = client
    travel 1.hour do
      deliver(delivery, fake)
    end

    assert fake.requested?
    assert delivery.reload.succeeded?
  end

  test "a ping is sent although no subscription matches it" do
    delivery = @endpoint.ping!

    fake = client
    deliver(delivery, fake)

    assert fake.requested?
    assert delivery.reload.succeeded?
  end

  test "a cancellation fires on_delivery_canceled and reports its reason" do
    canceled = []
    reported = []
    first = create_delivery
    second = Angarium::Delivery.create!(event: Angarium::Event.create!(name: "invoice.voided", payload: {}), endpoint: @endpoint)
    @endpoint.update!(url: "https://203.0.113.11/hook", subscribed_events: ["invoice.paid"])
    second.update_columns(endpoint_generation: @endpoint.generation)

    subscriber = ActiveSupport::Notifications.subscribe("deliver.angarium") { |*, payload| reported << payload[:reason] }
    Angarium.config.on_delivery_canceled = ->(delivery, reason) { canceled << [delivery.id, reason] }
    deliver(first, client)
    deliver(second, client)

    assert_equal [[first.id, :url_changed], [second.id, :unsubscribed]], canceled
    assert_equal [:url_changed, :unsubscribed], reported
  ensure
    Angarium.config.on_delivery_canceled = nil
    ActiveSupport::Notifications.unsubscribe(subscriber)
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

  test "redeliver! does not send an unsubscribed delivery until the event is subscribed again" do
    delivery = create_delivery
    @endpoint.update!(subscribed_events: ["user.*"])
    deliver(delivery, client)
    assert delivery.reload.canceled?

    delivery.redeliver!(force: true)
    fake = client
    deliver(delivery, fake)
    refute fake.requested?
    assert delivery.reload.canceled?

    @endpoint.update!(subscribed_events: ["invoice.*"])
    delivery.redeliver!
    fake = client
    deliver(delivery, fake)
    assert fake.requested?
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
    stale.update!(url: "https://203.0.113.12/hook")

    assert_equal 2, @endpoint.reload.generation
  end
end
