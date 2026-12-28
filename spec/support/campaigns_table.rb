# frozen_string_literal: true

# Campaign storage is owned outside this repository. Create only the columns
# needed by the CRM model specs, then remove the table after those examples.
module CampaignsTable
  module_function

  def create!
    connection = ActiveRecord::Base.connection
    return if connection.table_exists?(:campaigns)

    connection.create_table :campaigns, id: :uuid do |t|
      t.string :name, null: false
      t.string :title
      t.string :type
      t.datetime :deleted_at
      t.timestamps
    end
    @created = true
    Campaign.reset_column_information
  end

  def drop!
    return unless @created

    ActiveRecord::Base.connection.drop_table(:campaigns, if_exists: true)
    @created = false
    Campaign.reset_column_information
  end
end
