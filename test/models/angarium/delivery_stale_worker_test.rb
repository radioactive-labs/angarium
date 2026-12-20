require "test_helper"

# A worker that stalls past delivering_timeout can resume after the reaper has
# requeued its delivery and another worker has claimed it. These tests run the
# second worker from inside the first one's HTTP request, so the first worker
# finishes last with a stale claim.
class Angarium::DeliveryStaleWorkerTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  class InterleavingClient
    def initialize(result, &during_request)
      @result = result
      @during_request = during_request
    end

    def post(url, body:, headers:, addresses: nil)
      @during_request&.call
      @result
    end
  end

  setup do
    @owner = Owner.create!(name: "Acme")
    @endpoint = Angarium::Endpoint.create!(
      owner: @owner, name: "e", url: "https://203.0.113.10/hook", subscribed_events: ["*"]
    )
    @event = Angarium::Event.create!(name: "invoice.paid", payload: {"id" => 1})
    @delivery = Angarium::Delivery.create!(event: @event, endpoint: @endpoint)
    clear_enqueued_jobs
  end

  def result(code)
    Angarium::Client::Result.new(success: code < 300, code: code, body: "", duration: 0.0, headers: {})
  end

  # The first worker sends and gets `stale_code`. While its request is open,
  # the reaper requeues the delivery and a second worker delivers it with
  # `fresh_code`.
  def race(stale_code:, fresh_code:)
    stale_worker = InterleavingClient.new(result(stale_code)) do
      assert_equal 1, Angarium::Delivery.reap_stalled(older_than: 0.seconds)
      clear_enqueued_jobs
      Angarium::Delivery.find(@delivery.id).deliver!(client: InterleavingClient.new(result(fresh_code)))
    end
    Angarium.config.stub(:retry_schedule, [60, 120]) do
      @delivery.deliver!(client: stale_worker)
    end
    @delivery.reload
  end

  test "a stale failure does not move a succeeded delivery back to pending" do
    race(stale_code: 500, fresh_code: 200)

    assert @delivery.succeeded?
    assert_nil @delivery.next_attempt_at
    assert_no_enqueued_jobs
  end

  test "a stale failure does not schedule a second retry" do
    race(stale_code: 500, fresh_code: 500)

    assert @delivery.pending?
    assert_equal 2, @delivery.attempt_count
    assert_equal 1, enqueued_jobs.size
  end

  test "a stale success does not overwrite a scheduled retry" do
    race(stale_code: 200, fresh_code: 500)

    assert @delivery.pending?
    assert @delivery.next_attempt_at.present?
  end

  test "the stale worker still records its attempt" do
    race(stale_code: 500, fresh_code: 200)

    assert_equal [200, 500], @delivery.delivery_attempts.order(:id).pluck(:response_code)
  end

  test "a stale worker reports its outcome as stale" do
    outcomes = []
    subscriber = ActiveSupport::Notifications.subscribe("deliver.angarium") { |*, payload| outcomes << payload[:outcome] }
    race(stale_code: 500, fresh_code: 200)

    assert_equal [:delivered, :stale], outcomes
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  test "a stale worker cannot finish a newer claim that reuses its attempt_count after redeliver!" do
    stale_worker = InterleavingClient.new(result(200)) do
      travel 1.second do
        Angarium::Delivery.find(@delivery.id).redeliver!
        clear_enqueued_jobs
        assert Angarium::Delivery.find(@delivery.id).send(:claim_for_attempt!)
      end
    end
    @delivery.deliver!(client: stale_worker)
    @delivery.reload

    assert @delivery.delivering?
    assert_equal 1, @delivery.attempt_count
  end
end
