class ConvertSharesToModel < ActiveRecord::Migration[7.1]
  def change
    add_column :shares, :id, :primary_key
    add_column :shares, :can_edit, :boolean, default: true, null: false
    add_index :shares, [:notebook_id, :user_id], unique: true
  end
end