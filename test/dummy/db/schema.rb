# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[7.1].define(version: 2026_07_04_000101) do
  create_table "angarium_deliveries", force: :cascade do |t|
    t.integer "attempt_count", default: 0, null: false
    t.datetime "created_at", null: false
    t.bigint "endpoint_id", null: false
    t.bigint "event_id", null: false
    t.integer "endpoint_generation", default: 0, null: false
    t.boolean "forced", default: false, null: false
    t.datetime "last_attempt_at"
    t.datetime "next_attempt_at"
    t.string "state", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.index ["endpoint_id", "created_at"], name: "idx_angarium_deliveries_on_endpoint_created_at"
    t.index ["event_id"], name: "index_angarium_deliveries_on_event_id"
    t.index ["state", "last_attempt_at"], name: "idx_angarium_deliveries_on_state_last_attempt"
  end

  create_table "angarium_delivery_attempts", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "delivery_id", null: false
    t.float "duration"
    t.string "error"
    t.text "response_body"
    t.integer "response_code"
    t.datetime "updated_at", null: false
    t.index ["created_at"], name: "idx_angarium_attempts_on_created_at"
    t.index ["delivery_id", "created_at"], name: "idx_angarium_attempts_on_delivery_created_at"
  end

  create_table "angarium_endpoints", force: :cascade do |t|
    t.boolean "allow_private_network", default: false, null: false
    t.json "allowed_networks", null: false
    t.integer "consecutive_failures", default: 0, null: false
    t.datetime "created_at", null: false
    t.json "custom_headers"
    t.integer "generation", default: 0, null: false
    t.string "name", null: false
    t.string "owner_id", null: false
    t.string "owner_type", null: false
    t.text "previous_signing_secret"
    t.datetime "secret_rotated_at"
    t.string "status", default: "enabled", null: false
    t.datetime "status_changed_at"
    t.text "signing_secret", null: false
    t.json "subscribed_events", null: false
    t.datetime "updated_at", null: false
    t.text "url", null: false
    t.index ["owner_type", "owner_id", "created_at"], name: "idx_angarium_endpoints_on_owner_created_at"
  end

  create_table "angarium_events", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "name", null: false
    t.json "payload", null: false
    t.datetime "updated_at", null: false
  end

  create_table "owners", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "name"
    t.datetime "updated_at", null: false
  end

  create_table "uuid_owners", id: :string, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "name"
    t.datetime "updated_at", null: false
  end

  add_foreign_key "angarium_deliveries", "angarium_endpoints", column: "endpoint_id"
  add_foreign_key "angarium_deliveries", "angarium_events", column: "event_id"
  add_foreign_key "angarium_delivery_attempts", "angarium_deliveries", column: "delivery_id"
end
