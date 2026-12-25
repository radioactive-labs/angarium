require "test_helper"

# A retry waits in "pending" for the DeliverJob that handle_failure! schedules.
# If that job never runs, or runs before next_attempt_at by its worker's clock
# and the claim refuses it, no job is left for the delivery. reap_stalled
# requeues these once their retry is overdue by delivering_timeout.
class Angarium::DeliveryStrandedPendingTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @owner = Owner.create!(name: "Acme")
    @endpoint = Angarium::Endpoint.create!(
      owner: @owner, name: "e", url: "https://203.0.113.10/hook",
      signing_secret: "shh", subscribed_events: ["*"]
    )
    @event = Angarium::Event.create!(name: "invoice.paid", payload: {})
    @failing = FakeAngariumClient.new(
      Angarium::Client::Result.new(success: false, code: 500, body: "boom", duration: 0.0)
    )
    @ok = FakeAngariumClient.new(
      Angarium::Client::Result.new(success: true, code: 200, body: "ok", duration: 0.0)
    )
  end

  # A delivery whose first attempt failed and whose retry job never reached
  # the queue: pending, a next_attempt_at about a minute out, and no job.
  def stranded_retry
    delivery = Angarium::Delivery.create!(event: @event, endpoint: @endpoint)
    clear_enqueued_jobs
    yield delivery
    delivery.reload
    assert delivery.pending?, "expected pending, was #{delivery.state}"
    assert delivery.next_attempt_at.present?
    assert_no_enqueued_jobs
    delivery
  end

  # reap_stalled requeues the delivery, and the requeued job delivers it.
  def assert_recovered(delivery)
    assert_equal 1, Angarium::Delivery.reap_stalled
    assert_enqueued_with(job: Angarium::DeliverJob, args: [delivery.id])
    Angarium::Client.stub(:new, @ok) { perform_enqueued_jobs }
    assert delivery.reload.succeeded?, "expected succeeded, was #{delivery.state}"
    assert_equal 2, delivery.attempt_count
  end

  test "reap_stalled requeues a retry whose enqueue raised" do
    Angarium.config.stub(:retry_schedule, [60]) do
      # The attempt fails and handle_failure! saves the row as pending, then
      # the retry enqueue raises (an adapter that raises its own error, such
      # as Solid Queue's SolidQueue::Job::EnqueueError).
      delivery = stranded_retry do |d|
        Angarium::DeliverJob.stub(:set, ->(**) { raise "queue unavailable" }) do
          assert_raises(RuntimeError) { d.deliver!(client: @failing) }
        end
      end

      travel(1.hour) { assert_recovered(delivery) }
    end
  end

  test "reap_stalled requeues a retry that Active Job reported as not enqueued" do
    Angarium.config.stub(:retry_schedule, [60]) do
      # The adapter raises ActiveJob::EnqueueError. Active Job rescues it and
      # perform_later returns false, so the attempt finishes with no error.
      delivery = stranded_retry do |d|
        adapter = Angarium::DeliverJob.queue_adapter
        adapter.stub(:enqueue_at, ->(*) { raise ActiveJob::EnqueueError, "queue unavailable" }) do
          d.deliver!(client: @failing)
        end
      end

      travel(1.hour) { assert_recovered(delivery) }
    end
  end

  test "reap_stalled requeues a retry whose job ran 2 seconds early" do
    Angarium.config.stub(:retry_schedule, [60]) do
      delivery = Angarium::Delivery.create!(event: @event, endpoint: @endpoint)
      clear_enqueued_jobs
      delivery.deliver!(client: @failing) # attempt 1 fails, retry scheduled
      assert_enqueued_jobs 1, only: Angarium::DeliverJob
      due = delivery.reload.next_attempt_at
      clear_enqueued_jobs # the queue hands that one job to a worker

      # The worker's clock reads 2 seconds before next_attempt_at, so the claim
      # refuses the job and nothing new is enqueued.
      travel_to(due - 2.seconds) do
        assert_nil Angarium::DeliverJob.perform_now(delivery.id)
      end
      assert_no_enqueued_jobs
      assert delivery.reload.pending?
      assert_equal 1, delivery.attempt_count

      travel_to(due + 1.hour) { assert_equal 1, Angarium::Delivery.reap_stalled }
      assert_enqueued_with(job: Angarium::DeliverJob, args: [delivery.id])

      # The same slow worker picks up the requeued job. Its clock still reads 2
      # seconds behind the reaper's, and it claims the job this time.
      travel_to(due + 1.hour - 2.seconds) do
        Angarium::Client.stub(:new, @ok) { perform_enqueued_jobs }
      end
      assert delivery.reload.succeeded?, "expected succeeded, was #{delivery.state}"
      assert_equal 2, delivery.attempt_count
    end
  end

  test "reap_stalled requeues an overdue retry again if the requeued job is lost too" do
    delivery = Angarium::Delivery.create!(event: @event, endpoint: @endpoint)
    delivery.update_columns(state: "pending", attempt_count: 1, next_attempt_at: 2.hours.ago, updated_at: 2.hours.ago)
    clear_enqueued_jobs

    assert_equal 1, Angarium::Delivery.reap_stalled(older_than: 15.minutes)
    clear_enqueued_jobs # that job is lost as well

    travel(20.minutes) do
      assert_equal 1, Angarium::Delivery.reap_stalled(older_than: 15.minutes)
    end
  end

  test "reap_stalled leaves a retry alone until it is overdue by delivering_timeout" do
    delivery = Angarium::Delivery.create!(event: @event, endpoint: @endpoint)
    delivery.update_columns(state: "pending", attempt_count: 1, next_attempt_at: 10.minutes.ago, updated_at: 1.hour.ago)
    clear_enqueued_jobs

    assert_equal 0, Angarium::Delivery.reap_stalled(older_than: 15.minutes)
    assert_no_enqueued_jobs
  end

  test "reap_stalled requeues an overdue retry once, not on every run" do
    delivery = Angarium::Delivery.create!(event: @event, endpoint: @endpoint)
    delivery.update_columns(state: "pending", attempt_count: 1, next_attempt_at: 1.hour.ago, updated_at: 1.hour.ago)
    clear_enqueued_jobs

    assert_equal 1, Angarium::Delivery.reap_stalled(older_than: 15.minutes)
    assert_equal 0, Angarium::Delivery.reap_stalled(older_than: 15.minutes)
    assert_enqueued_jobs 1, only: Angarium::DeliverJob
  end

  test "reap_stalled leaves deliveries held by a paused endpoint alone" do
    delivery = Angarium::Delivery.create!(event: @event, endpoint: @endpoint)
    @endpoint.pause!
    assert_nil delivery.deliver!(client: @ok) # held: pending, next_attempt_at nil
    assert delivery.reload.pending?
    assert_nil delivery.next_attempt_at
    clear_enqueued_jobs

    travel(1.hour) do
      assert_equal 0, Angarium::Delivery.reap_stalled
      assert_no_enqueued_jobs
    end
  end
end
