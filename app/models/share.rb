class Share < ApplicationRecord
  belongs_to :notebook
  belongs_to :user

  validates :user_id, uniqueness: { scope: :notebook_id }

  after_commit :reindex_notebook

  private

  def reindex_notebook
    notebook.reindex
  end
end
