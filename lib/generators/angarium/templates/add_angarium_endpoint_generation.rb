class AddAngariumEndpointGeneration < ActiveRecord::Migration[7.1]
  def change
    # Rows that exist before this migration all start at 0, so deliveries
    # already queued still match their endpoint and go out as before.
    add_column :angarium_endpoints, :generation, :integer, null: false, default: 0
    add_column :angarium_deliveries, :endpoint_generation, :integer, null: false, default: 0
  end
end
