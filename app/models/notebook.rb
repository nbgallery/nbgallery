# Notebook model
class Notebook < ApplicationRecord
  before_destroy { |notebook| Commontator::Comment.where(thread_id: notebook.id).destroy_all }
  before_destroy { |notebook| Subscription.where(sub_type: "notebook").where(sub_id: notebook.id).destroy_all }
  belongs_to :owner, polymorphic: true
  belongs_to :creator, class_name: 'User', inverse_of: 'notebooks_created'
  belongs_to :updater, class_name: 'User', inverse_of: 'notebooks_updated'
  has_one :notebook_summary, dependent: :destroy, autosave: true
  if GalleryConfig.storage.database_notebooks
    has_one :notebook_file, dependent: :destroy
    after_save { |notebook| notebook.link_notebook_file }
  end
  has_many :notebook_dailies, dependent: :destroy
  has_many :change_requests, dependent: :destroy
  has_many :tags, dependent: :destroy
  has_many :clicks, dependent: :destroy
  has_many :notebook_similarities, dependent: :destroy
  has_many :users_also_views, dependent: :destroy
  has_many :feedbacks, dependent: :destroy
  has_and_belongs_to_many :shares, class_name: 'User', join_table: 'shares'
  has_and_belongs_to_many :stars, class_name: 'User', join_table: 'stars'
  has_many :code_cells, dependent: :destroy
  has_many :executions, through: :code_cells
  has_many :execution_histories, dependent: :destroy
  has_many :revisions, dependent: :destroy
  has_many :reviews, dependent: :destroy
  has_many :subscriptions, as: :sub, dependent: :destroy
  has_many :resources, dependent: :destroy
  has_one :deprecated_notebook

  acts_as_commontable # dependent: :destroy # requires commontator 5.1

  validates :uuid, :title, :description, :owner, presence: true
  validates :title, format: { with: /\A[^:\/\\]+\z/, message: 'must not contain a colon, forward-slash or back-slash ( : / \\ ). Format your title differently or use an alternate glyph or full width variant such as (꞉／＼).' }
  validates :title, length: { maximum: 255 }
  validates :public, not_nil: true
  validates :uuid, uniqueness: { case_sensitive: false }
  validates :uuid, uuid: true

  after_destroy :remove_content

  searchkick \
    word_start: [:title],
    highlight: [:title, :description, :body],
    callbacks: :async

  # Custom searchable fields
  def self.custom_search_data(notebook)
    {}
  end

  def search_data
    {
      # Permissions
      public: public,
      owner_type: owner_type,
      owner_id: owner_id,
      shares: shares.map(&:id),

      # Sorting fields
      updated_at: content_updated_at,
      created_at: created_at,
      title_sort: Notebook.groom(title).downcase,
      views: num_views,
      stars: num_stars,
      runs: num_runs,
      downloads: num_downloads,
      health: health,
      trendiness: trendiness,

      # Search fields
      lang: lang,
      title: Notebook.groom(title),
      body: notebook_body,
      tags: tags.map(&:tag_text),
      description: description,
      owner: owner_name,
      owner_description: owner_description,
      creator: creator_name,
      creator_description: creator_description,
      updater: updater_name,
      updater_description: updater_description,
      package: notebook.packages,
      verified: verified == true,
      unapproved: unapproved == true,
      active: deprecated == false
    }.merge!(self.class.custom_search_data(self))
  end

  def notebook_body
    notebook&.text || ""
  rescue JupyterNotebook::BadFormat
    ""
  rescue => e
    Rails.logger.error("Notebook #{id} indexing error: #{e.message}")
    ""
  end

  def owner_name
    owner.is_a?(User) ? owner.user_name : owner.name
  end

  def owner_description
    owner.is_a?(User) ? owner.name : owner.description
  end

  def creator_name
    creator&.user_name || "Unknown"
  end

  def creator_description
    creator&.name || "Unknown"
  end

  def updater_name
    updater&.user_name || "Unknown"
  end

  def updater_description
    updater&.name || "Unknown"
  end

  attr_accessor :fulltext_snippet
  attr_accessor :fulltext_score
  attr_accessor :fulltext_reasons

  # Exception for uploads with bad parameters
  class BadUpload < RuntimeError
    attr_reader :errors

    def initialize(message, errors=nil)
      super(message)
      @errors = errors
    end

    def message
      msg = super
      if errors
        msg + ': ' + errors.full_messages.join('; ')
      else
        msg
      end
    end
  end

  # Constructor
  def initialize(*args, &block)
    super(*args, &block)
    # Go ahead and create a default summary
    self.notebook_summary = NotebookSummary.new(
      views: 1,
      unique_views: 1,
      trendiness: 1.0
    )
    self.content_updated_at = Time.current
  end

  def index_notebook
    begin
      reindex
    rescue Exception => e
      Rails.logger.error("Opensearch is unreachable")
      Rails.logger.error(e)
    end
    return true
  end

  #########################################################
  # Extension points
  #########################################################

  include ExtendableModel

  # Cleans up a string for display
  def self.groom(str)
    str
  end

  # Custom permissions for notebook read
  def self.custom_permissions_read(_notebook, _user, _use_admin=false)
    true
  end

  # Custom permissions for notebook edit
  def self.custom_permissions_edit(_notebook, _user, _use_admin=false)
    true
  end

  # Custom permission checking for mysql query
  def self.custom_permissions_sql(relation, _user, _use_admin=false)
    relation
  end

  # Custom permission checking for opensearch fulltext query
  def self.custom_permissions_searchkick(_user)
    {}
  end

  def self.custom_simplify_email?(_notebook, _message)
    return false
  end

  #########################################################
  # Database helpers
  #########################################################

  # Helper function to join things with a permissions clause
  # Tip: if 'thing' is based on another class instead of Notebook, you'll
  # probably need to have .joins(:notebook) in it.
  def self.readable_join(thing, user, use_admin=false)
    relation =
      if user.member?
        thing
          .joins("LEFT OUTER JOIN shares ON (shares.notebook_id = notebooks.id AND shares.user_id = #{user.id})")
          .where(
            '(public = 1) OR ' \
            "(owner_type = 'User' AND owner_id = ?) OR " \
            "(owner_type = 'Group' AND owner_id IN (?)) OR " \
            '(shares.user_id = ?) OR ' \
            '(?)',
            user.id,
            user.groups.map(&:id),
            user.id,
            (use_admin && user.admin?)
          )
      else
        thing.where('(public = 1)')
      end
    custom_permissions_sql(relation, user, use_admin)
  end

  # Scope that returns all notebooks readable by the given user
  def self.readable_by(user, use_admin=false)
    readable_join(Notebook, user, use_admin)
  end

  # Readable joined with summary + suggestions.
  # This is used so we can sort by notebook fields as well as
  # suggestion score, num views/stars/runs.
  def self.readable_megajoin(user, use_admin=false)
    # Get the name of the suggested_notebooks -> user_id foreign key
    @suggested_notebooks_user_id_fk ||= SuggestedNotebook
      .connection
      .foreign_keys(:suggested_notebooks)
      .select {|fk| fk.from_table == :suggested_notebooks && fk.to_table == 'users'}
      .first
      &.options
      &.dig(:name)

    relation = readable_by(user, use_admin)
      .joins('JOIN notebook_summaries ON (notebook_summaries.notebook_id = notebooks.id)')

    # Sometimes MySQL chooses the wrong index for this join and the query is very slow
    hint = ''
    hint = "USE INDEX (#{@suggested_notebooks_user_id_fk})" if @suggested_notebooks_user_id_fk
    prefix = "LEFT OUTER JOIN suggested_notebooks #{hint} ON (suggested_notebooks.notebook_id = notebooks.id"
    relation =
      if user.member?
        relation.joins(prefix + " AND suggested_notebooks.user_id = #{user.id})")
      else
        relation.joins(prefix + ' AND suggested_notebooks.user_id IS NULL)')
      end

    # Notebooks with no health score get default 0.5 for "unknown"
    # Health is scaled to [-1, 1] for overall score to penalize unhealthy notebooks.
    score_str = '(IF(SUM(score), SUM(score), 0.0) + trendiness + IF(review, review, 0.0) + ' \
      'IF(health IS NOT NULL, 2.0 * health - 1.0, 0.0)) AS score'
    relation
      .select([
        'notebooks.*',
        'views',
        'stars',
        'runs',
        'downloads',
        'IF(health IS NOT NULL, health, 0.5) AS health',
        'trendiness',
        SuggestedNotebook.reasons_sql,
        'IF(SUM(score), SUM(score), 0.0) as recscore',
        score_str
      ].join(', '))
      .group('notebooks.id')
  end

  # Helper function to join things with a permissions clause
  def self.editable_join(thing, user, use_admin=false)
    relation = thing
      .joins("LEFT OUTER JOIN shares ON (shares.notebook_id = notebooks.id AND shares.user_id = #{user.id})")
      .where(
        "(owner_type = 'User' AND owner_id = ?) OR " \
        "(owner_type = 'Group' AND owner_id IN (?)) OR " \
        '(shares.user_id = ?) OR ' \
        '(?)',
        user.id,
        user.groups_editor.map(&:id),
        user.id,
        (use_admin && user.admin?)
      )
    custom_permissions_sql(relation, user, use_admin)
  end

  # Scope that returns all notebooks editable by the given user
  def self.editable_by(user, use_admin=false)
    editable_join(Notebook, user, use_admin)
  end

  # Language => count for the given user
  def self.language_counts(user, show_deprecated = "false")
    if(show_deprecated == "true")
      deprecated_where = "1 = 1"
    else
      deprecated_where = "deprecated = False"
    end
    languages = Notebook.readable_by(user).where(deprecated_where).group(:lang).count.map {|k, v| [k, nil, v]}
    python2 = Notebook.readable_by(user).where(deprecated_where).where(lang: 'python').where("lang_version LIKE '2%'").count
    python3 = Notebook.readable_by(user).where(deprecated_where).where(lang: 'python').where("lang_version LIKE '3%'").count
    languages += [['python', '2', python2], ['python', '3', python3]]
    languages.sort_by {|lang, _version, _count| lang.downcase}
  end

  # Get user-specific notebook boosts based on recommendations, health, etc
  def self.fulltext_boosts(user)
    boosts = except(:includes).readable_megajoin(user).order('score DESC').limit(100)
    boosts = boosts.map do |nb|
      scores = [
        "boost=#{format('%4.2f', nb.attributes['score'] || 0)}",
        "rec=#{format('%4.2f', nb.attributes['recscore'] || 0)}",
        "h=#{format('%4.2f', nb.attributes['health'] || 0)}",
        "t=#{format('%4.2f', nb.attributes['trendiness'] || 0)}",
        "r=#{format('%4.2f', nb.attributes['review'] || 0)}"
      ]
      if nb.score < 0
        nb.score = 0
      end
      [nb.id, { reasons: nb.reasons, score: nb.score || 0, boosts: scores.join('/') }]
    end
    boosts.to_h
  end

  def self.merge_permissions_hash(h1, h2)
    merged_hash = {}

    # separate or conditions from other pairs
    or_conditions = (h1[:_or] || []) | (h2[:_or] || [])
    and_conditions = (h1[:_and] || []) | (h2 [:_and] || [])

    h1.delete(:_or) if h1.include?(:_or)
    h1.delete(:_and) if h1.include?(:_and)
    h2.delete(:_or) if h2.include?(:_or)
    h2.delete(:_and) if h2.include?(:_and)

    merged_hash[:_or] = or_conditions unless or_conditions.blank?
    merged_hash[:_and] = and_conditions unless and_conditions.blank?

    # merge remaining pairs
    merged_hash.merge!(h1)
    merged_hash.merge!(h2)
    merged_hash
  end

  # Permissions logic for queries to opensearch
  def self.search_permissions(user, use_admin=false)
    all_permissions = {}
    permissions = {}

    unless use_admin
      group_ids = user.groups.pluck(:id)
      or_conditions = [
        { public: true },
        { owner_type: "User", owner_id: user.id }
      ]

      if user.member?
        or_conditions << { shares: user.id }
      end
      if group_ids.any?
        or_conditions << { owner_type: "Group", owner_id: group_ids }
      end
      permissions = {_or: or_conditions}
    end

    custom_permissions = custom_permissions_searchkick(user)
    if custom_permissions.present?
      all_permissions = permissions.blank? ? custom_permissions : merge_permissions_hash(permissions, custom_permissions)
    else
      all_permissions = permissions
    end
    all_permissions
  end

  def self.fulltext_search(text, user, user_boost_info, opts = {})
    page = opts[:page] || 1
    per_page = opts[:per_page] || GalleryConfig.pagination.notebooks_per_page
    sort = opts[:sort] || :_score
    sort_by = sort_by_field(sort, opts[:sort_dir])
    use_admin = opts[:use_admin] || false

    # Creating query filters and boosts
    parsed = parse_search_text(text)
    where_filters = define_search_filters(parsed[:fields], user, opts, use_admin)
    user_boosts = user_boost_info.map{|id, info| {value: id, factor: (info[:score]||0)*5.0}}

    search(
      parsed[:text],
      page: page,
      per_page: per_page,
      where: where_filters,
      fields: [
        "title^50",
        "description^10",
        "owner^15",
        "owner_description^15"
      ],
      boost_where: {id: user_boosts, verified: { value: true, factor: 100 }},
      order: sort_by,
      highlight: {
        fields: {
          title: {},
          description: {}
        }
      },
    )
  end

  ##############################################################
  # build the needed conditional structures for searchkick
  ##############################################################
  def self.parse_search_text(text)
    tokens = text.split(/\s+(?=(?:[^"]*"[^"]*")*[^"]*$)/)
    filtered_text = tokens.reject { |w| w =~ /[^:]+:.*+/ }
                          .join(" ")
    keywords = tokens.select { |w| w =~ /[^:]+:[^:]+/ }
    search_fields = {}
    allowed_fields = %w[
      owner creator updater description tags lang
      title user package active created updated
    ]

    keywords.each do |keyword|
      field, value = keyword.split(":", 2)
      value = value.gsub('"','')
      if allowed_fields.include?(field)
        (search_fields[field] ||= []) << value
      else
        filtered_text += " #{field} #{value}"
      end
    end
    filtered_text = filtered_text.blank? ? "*" : filtered_text
    { text: filtered_text, fields: search_fields }
  end

  def self.define_search_filters(search_fields, user, opts, use_admin)
    where = {}

    # visibility flags
    where[:active] = true unless opts[:show_deprecated] == "true"
    where[:unapproved] = false unless opts[:show_unapproved] == "true"
    where[:verified] = true if opts[:show_verified] == "true"

    # advanced field filters
    search_fields.each do |field, values|
      case field
      when "package"
        where[:package] = values.first.start_with?("-") ? { not: values.first[1..] } : values.first
      when "created", "updated"
        date_field = field == "created" ? :created_at : :updated_at
        where[date_field] = parse_date_filter(values.first)
      when "user"
        where[:_or] ||= []
        where[:_or] << { owner: values.first.start_with?("-") ? { not: values.first[1..] } : values.first }
        where[:_or] << { creator: values.first.start_with?("-") ? { not: values.first[1..] } : values.first }
        where[:_or] << { updater: values.first.start_with?("-") ? { not: values.first[1..] } : values.first }
      else
        where[field.to_sym] = values.first.start_with?("-") ? { not: values.first[1..] } : values.first
      end
    end
    merge_permissions_hash(where, search_permissions(user, use_admin))
  end

  def self.parse_date_filter(date)
    # parse date and properly format
    greater = lesser = nil
    begin
      if date =~ /^>/
        greater = Time.zone.parse(date[1..]).beginning_of_day.utc
      elsif date =~ /^</
        lesser = Time.zone.parse(value[1..]).beginning_of_day.utc
      else
        date = Time.zone.parse(date)
        greater = date.beginning_of_day.utc
        lesser  = date.end_of_day.utc
      end
    rescue => e
      Rails.logger.error(e.message)
    end

    # creating date filter
    date_filter = {}
    return {} if greater.nil? && lesser.nil?
    date_filter[:gt] = greater.iso8601(3) unless greater.nil?
    date_filter[:lt] = lesser.iso8601(3) unless lesser.nil?
    date_filter
  end

  def self.sort_by_field(sort, sort_dir)
    sort = :_score if sort == :score || sort.nil?
    if sort_dir.present? && sort
      { sort => sort_dir }
    elsif sort
      return { sort => :desc } unless sort == :title_sort
      { sort => :asc }
    end
  end

  def fulltext_hit(hit, user, boosts)
    # highlight snippets
    if (highlight = hit["highlight"])
      snippets = []

      snippets << highlight["description.analyzed"]&.first
      snippets << highlight["title.analyzed"]&.first

      self.fulltext_snippet = snippets.compact.join(" ... ")
    else
      self.fulltext_snippet = nil
    end

    # score
    score = hit["_score"]
    if user.admin? && score
      score_text = "score=#{format('%.2f', score)}"
      boost_text = boosts.dig(hit["_id"], :boosts) || "boost=0.0"

      self.fulltext_snippet ||= ""
      self.fulltext_snippet += " [#{score_text} #{boost_text}]"
    end
    self.fulltext_score = score
    self.fulltext_reasons = boosts.dig(self.id, :reasons)
  end

  def self.get(user, opts={})
    if opts[:q]
      boosts = fulltext_boosts(user)
      results = fulltext_search(opts[:q], user, boosts, opts)
      notebooks = results.includes(:creator, { updater: :user_summary }, :owner, :tags, :notebook_summary)
      notebooks.with_hit.each{|notebook, hit| notebook.fulltext_hit(hit, user, boosts)}
      notebooks
    else
      page = opts[:page] || 1
      per_page = opts[:per_page] || GalleryConfig.pagination.notebooks_per_page
      sort = opts[:sort] || :score
      sort_dir = opts[:sort_dir] || :desc
      use_admin = opts[:use_admin].nil? ? false : opts[:use_admin]

      order =
        if %i[stars views runs downloads score health trendiness].include?(sort)
          "#{sort} #{sort_dir.upcase}"
        elsif sort == :title_sort
          "title"
        else
          "notebooks.#{sort} #{sort_dir.upcase}"
        end

      # TODO: #360 - Fix when tag is normalized
      readable_megajoin(user, use_admin)
        .includes(:creator, { updater: :user_summary }, :owner, :tags, :notebook_summary)
        .order(order)
        .paginate(page: page, per_page: per_page)
    end
  end

  # Notebooks with high user view overlap, filtered by permissions
  def users_also_viewed(user, use_admin=false)
    other = users_also_views
      .includes(:other_notebook)
      .joins('JOIN notebooks ON notebooks.id = users_also_views.other_notebook_id')
    Notebook.readable_join(other, user, use_admin).order(score: :desc)
  end

  # Notebooks similar to this one, filtered by permissions
  def similar_for(user, use_admin=false)
    similar = notebook_similarities
      .includes(:other_notebook)
      .joins('JOIN notebooks ON notebooks.id = notebook_similarities.other_notebook_id')
    Notebook.readable_join(similar, user, use_admin).order(score: :desc)
  end

  module SearchkickWhereToOpensearch
    module_function

    def convert(where)
      converted_where = build_clause(where)
      converted_where
    end

    def build_clause(obj)
      case obj
      when Hash
        build_hash(obj)
      when Array
        obj.map { |e| build_clause(e) }
      else
        raise ArgumentError, "Unsupported where structure: #{obj.inspect}"
      end
    end

    def build_hash(where_hash)
      if where_hash.key?(:_or)
        return {
          bool: {
            should: build_clause(where_hash[:_or]),
            minimum_should_match: 1
          }
        }
      end

      if where_hash.key?(:_and)
        return {
          bool: {
            must: build_clause(where_hash[:_and])
          }
        }
      end

      if where_hash.key?(:_not)
        return {
          bool: {
            must_not: [build_clause(where_hash[:_not])]
          }
        }
      end

      where_clauses = where_hash.map{ |k, v| field_clause(k,v) }
      return where_clauses.first if where_clauses.size == 1
      { bool: { must: where_clauses } }
    end

    def field_clause(field, value)
      if value.nil?
        return {
          bool: {
            must_not: [
              { exists: { field: field } }
            ]
          }
        }
      end

      if value.is_a?(Hash) && value.key?(:not)
        not_value = value[:not].is_a?(Array) ? field_clause(field, value[:not]) : { term: { field => value[:not] } }
        return {
          bool: {
            must_not: [not_value]
          }
        }
      end

      if value.is_a?(Array)
        return { terms: { field => value } } unless value.include?(nil)
        new_value = []
        new_value << field_clause(field, nil)
        value.delete(nil)

        if value.size > 1
          new_value << { terms: { feild: value } }
        elsif value.size == 1
          new_value << { term: { field => value.first } }
        end

        return { bool: { should: new_value, minimum_should_match: 1 } }
      end

      if value.is_a?(Hash) && (value.keys & %i[gt gte lt lte]).any?
        return { range: { field => value.slice(:gt, :gte, :lt, :lte) } }
      end

      if value.is_a?(Hash) && value.key?(:exists)
        return { exists: { field: field } } if value[:exists]
        return {
          bool: {
            must_not: [{ exists: { field: field } }]
          }
        }
      end

      { term: { field => value } }
    end
  end

  # Notebooks similar to this one, filtered by permissions
  def more_like_this(user, opts={})
    page = opts[:page] || 1
    per_page = opts[:per_page] || opts[:count] || GalleryConfig.pagination.notebooks_per_page
    use_admin = opts[:use_admin].nil? ? false : opts[:use_admin]
    filters = [{ bool: { must_not: { term: { _id: id } } } }]

    # convert searchkik's where query to opensearch query DSL
    searchkick_permissions = Notebook.search_permissions(user, use_admin)
    searchkick_permissions.each{ |k, v| filters << SearchkickWhereToOpensearch.convert({k=>v}) }

    begin
      Notebook.search(
        body: {
          query: {
            bool: {
              must: {
                more_like_this: {
                  fields: [:title, :description, :tags],
                  like: [
                    {
                      _index: Notebook.search_index.name,
                      _id: id
                    }
                  ],
                  min_term_freq: 1,
                  min_doc_freq: 1
                }
              },
              filter: filters
            }
          }
        },
        page: page,
        per_page: per_page
      )
    rescue StandardError => e
      Rails.logger.error("Opensearch error: #{e.message}")
      Notebook.none
    end
  end

  # Partial snippet from recommendation reasons
  def recommendation_snippet
    if fulltext_reasons
      "<em>#{fulltext_reasons.capitalize}</em>"
    elsif respond_to?(:reasons) && reasons
      "<em>#{reasons.capitalize}</em>"
    end
  end

  # Snippet from fulltext and/or suggestions
  def snippet(user)
    highlights = GalleryLib.escape_highlight(fulltext_snippet)
    recommendations = recommendation_snippet
    snippet =
      if highlights && recommendations
        "#{highlights}<br>#{recommendations}"
      elsif highlights
        highlights
      elsif recommendations
        recommendations
      else
        ''
      end
    show_score = (user.admin? && respond_to?(:score) && score && score >= 0.0)
    snippet += " <em>[#{format('%.4f', score)}]</em>" if show_score
    snippet
  end

  # Helper for custom read permissions
  def custom_read_check(user, use_admin=false)
    Notebook.custom_permissions_read(self, user, use_admin)
  end

  # Helper for custom edit permissions
  def custom_edit_check(user, use_admin=false)
    Notebook.custom_permissions_edit(self, user, use_admin)
  end

  # List of revisions that the user can see
  def revision_list(user, options={})
    # Only return revisions back until the most recent one the user can't see
    # unless stop_at_private is set to false.
    # For example if the nb was public then private then public, the user can't
    # see revisions from the first public time period, only the recent period,
    # unless stop_at_private option is set to false.
    use_admin = options[:use_admin] || false
    max = options[:max]
    exclude_metadata = options[:exclude_metadata] || false
    stop_at_private = options[:stop_at_private] || true
    allowed = []
    revisions.order(created_at: :desc).each do |rev|
      break unless !stop_at_private || user.can_read_revision?(rev, use_admin)
      allowed << rev unless exclude_metadata && rev.revtype == 'metadata'
      break if max && allowed.count >= max
    end
    allowed
  end

  # Map of commit_id => revision for revisions the user can see
  def revision_map(user, use_admin=false)
    revision_list(user, use_admin: use_admin)
      .reject {|rev| rev.revtype == 'metadata'}
      .map {|rev| [rev.commit_id, rev]}
      .to_h
  end

  #########################################################
  # Review methods
  #########################################################

  def self.reviewable?(notebook)
    GalleryConfig.reviews_enabled && notebook.deprecated_notebook.nil? && (notebook.public? || GalleryConfig.enable_private_notebook_reviews) && active?(notebook)
  end

  def set_verification(state)
    update(verified: state)
  end

  def set_unapproved(state)
    update(unapproved: state)
  end

  # no paramater assumes revision history is off and/or looking for the most recent revision for unapproved status
  # if a version is given assumption is given revision history is on
  def unapproved?(revision=nil)
    nb_reviews = revision.nil? ? reviews.where(notebook_id: id, status: 'unapproved').last : reviews.where(revision_id: revision, status: 'unapproved').last
    nb_reviews.nil? ? false : nb_reviews.recent?(revision)
  end

  # Does notebook have a recent review of this type?
  def recent_review?(revtype,revision=nil)
    if revision.present?
      reviews.where(revision_id: revision, revtype: revtype, status: 'approved').last&.recent?(revision)
    else
      reviews.where(revtype: revtype, status: 'approved').last&.recent?
    end
  end

  # check for notebooks current review status
  # none: no reviews are found
  # partial: at least one review with approved status has been found
  # full: all recent reviews have an approved status and notebook is verified
  def review_status(revision=nil)
    recent = 0
    total = 0
    GalleryConfig.reviews.to_a.each do |revtype, options|
      next unless options.enabled
      total += 1
      recent += 1 if recent_review?(revtype,revision)
    end
    if recent.zero?
      :none
    elsif recent == total
      :full
    else
      :partial
    end
  end

  # reproposes reviews for a notebooks new version
  # automatically sets the reviewer of previous version as reviewer of new version
  # carry forward queued status reviews is optional
  def repropose_nb_reviews(new_id, prev_id, carry_forward_queued=false)
    reviews.where(notebook_id: id, revision_id: prev_id).each do |review|
      reviewer_id = review.reviewer_id
      status = "claimed"
      if review.status == "queued"
        if carry_forward_queued
          review.revision_id = new_id
          review.save!
          next
        end
        status = "queued"
      end
      comment = "Review automatically reproposed for new version after previous version was unapproved."
      Review.create(:notebook_id => id, :revision_id => new_id, :reviewer_id => reviewer_id, :revtype => review.revtype, :status => status, :comment => comment)
      ReviewHistory.create(:review_id => reviews.last.id, :user_id => reviewer_id, :action => "Recreated", :comment =>  comment, :reviewer_id => reviewer_id)
    end
  end

  #########################################################
  # Raw content methods
  #########################################################

  # Location on disk
  def basename
    "#{uuid}.ipynb"
  end

  # Location on disk
  def filename
    File.join(GalleryConfig.directories.cache, basename)
  end

  # Git version basename - Used only for GitRepo class
  def git_basename
    "#{uuid}.txt"
  end

  # Git version full filename - Used only for GitRepo class
  def git_filename
    File.join(GalleryConfig.directories.repo, git_basename)
  end

  # Write out the git-friendly version - Used only for GitRepo class
  def save_git_version
    File.write(git_filename, notebook.to_git_format(uuid))
  end

  # The raw content from the file cache
  def content
    if GalleryConfig.storage.database_notebooks
      notebookFile = NotebookFile.where(save_type:"notebook",uuid: uuid).first
      notebookFile.content if !notebookFile.nil?
    else
      File.read(filename, encoding: 'UTF-8') if File.exist?(filename)
    end
  end

  # The JSON-parsed notebook from the file cache
  def notebook
    JupyterNotebook.new(content)
  end

  # Set new content in file cache and repo
  def content=(content)
    # Save to cache and update hashes
    if GalleryConfig.storage.database_notebooks
      notebookFile = NotebookFile.find_or_initialize_by(save_type: "notebook", uuid: uuid)
      notebookFile.content = content
      notebookFile.save
    else
      File.write(filename, content)
    end
    rehash

    # Update modified time in database
    self.content_updated_at = Time.current
  end

  # Ensure the NotebookFile entry is linked to the Notebook after the notebook_id is generated
  def link_notebook_file
    notebookFile = NotebookFile.where(save_type:"notebook",uuid: uuid).first
    notebookFile.notebook_id = id
    notebookFile.save
  end

  # Save new version of notebook
  def notebook=(notebook_obj)
    self.content = notebook_obj.pretty_json
  end

  # Remove the cached file
  def remove_content
    if GalleryConfig.storage.database_notebooks
      #Fail safe
      notebookFile = NotebookFile.where(save_type:"notebook",uuid: uuid, notebook_id: nil).first
      notebookFile.destroy if !notebookFile.nil?
    else
      File.unlink(filename) if File.exist?(filename)
    end
  end

  # Size on disk
  def size_on_disk
    File.exist?(filename) ? File.size(filename) : 0
  end


  #########################################################
  # Tag methods
  #########################################################

  # Add a tag (applied by user) to this notebook
  def add_tag(tag, user=nil)
    return unless tags.where(tag: tag).empty?
    tag = Tag.new(tag: tag, user: user, notebook: self)
    tags.push(tag) if tag.valid?
  end

  # Remove a tag from this notebook
  def remove_tag(tag)
    tags.where(tag: tag).destroy_all
  end

  # Set tags to the specified list
  def set_tags(tag_list, user=nil)
    tags.destroy_all
    tag_list.each {|tag| add_tag(tag, user)}
  end

  # Is notebook trusted?
  def trusted?
    !tags.where(tag: 'trusted').empty?
  end


  #########################################################
  # Click methods
  #########################################################

  # Delegate count methods to summary object
  delegate :health, :trendiness, to: :notebook_summary
  delegate :downloads, :unique_downloads, :runs, :unique_runs, :views, :unique_views, :stars,
           to: :notebook_summary,
           prefix: :num

  def compute_trendiness
    dailies = notebook_dailies.where('day >= ?', 30.days.ago.to_date).map(&:daily_score)
    if !dailies.empty?
      value = dailies.max
      nb_age = ((Time.current - created_at) / 1.month).to_i
      age_penalty = [nb_age * 0.05, 0.25].min
      value *= (1.0 - age_penalty)
      [value.round(2), 0.01].max
    else
      0.0
    end
  end

  def trendiness=(value)
    notebook_summary.update(trendiness: value)
  end

  def metrics
    metrics = {}
    NotebookSummary.attribute_names.each do |name|
      next if name == 'id' || name.end_with?('_id', '_at')
      metrics[name.to_sym] = notebook_summary.send(name.to_sym)
    end
    metrics[:edit_history_count] = edit_history.count
    metrics
  end

  # Enumerable list of notebook views
  def all_viewers
    clicks.where(action: 'viewed notebook')
  end

  def unique_click_helper(users)
    users
      .includes(:user)
      .select('user_id, COUNT(*) AS count, MAX(updated_at) AS last')
      .group(:user_id)
      .map {|c| [c.user, { count: c.count, last: c.last }]}
      .to_h
  end

  # Map of User => num views
  def unique_viewers
    unique_click_helper(all_viewers)
  end

  # Enumerable list of notebook downloads
  def all_downloaders
    clicks.where(action: 'downloaded notebook')
  end

  # Map of User => num downloads
  def unique_downloaders
    unique_click_helper(all_downloaders)
  end

  # Enumerable list of notebook runs
  def all_runners
    clicks.where(action: 'ran notebook')
  end

  # Map of User => num runs
  def unique_runners
    unique_click_helper(all_runners)
  end

  # Enumerable list of notebook executions (as recorded in clickstream)
  def all_executors
    clicks.where(action: 'executed notebook')
  end

  # Map of User => num executions (as recorded in clickstream)
  def unique_executors
    unique_click_helper(all_executors)
  end

  # Edit history
  def edit_history
    clicks.where(action: ['created notebook', 'edited notebook']).order(created_at: :desc)
  end


  #########################################################
  # Instrumentation
  #########################################################

  # Rehash this notebook
  def rehash
    self.code_cells = notebook.code_cells_source.each_with_index.map do |source, i|
      CodeCell.new(
        notebook: self,
        cell_number: i,
        md5: Digest::MD5.hexdigest(source),
        ssdeep: Ssdeep.from_string(source)
      )
    end
  end

  # Rehash all notebooks
  def self.rehash
    Notebook.find_each(&:rehash)
  end

  include Notebooks::HealthFunctions


  #########################################################
  # Misc methods
  #########################################################

  # User-friendly URL /notebooks/id-title-here
  def to_param
    "#{id}-#{title.parameterize}"
  end

  # Owner id string
  def owner_id_str
    owner.is_a?(User) ? owner.user_name : owner.gid
  end

  # Owner email
  def owner_email
    if owner.is_a?(User)
      [owner.email]
    else
      owner.editors.map(&:email)
    end
  end

  def simplify_email?(message)
    Notebook.custom_simplify_email?(self,message)
  end

  # include a static active method for defining in extensions
  def self.active?(notebook)
    notebook.present?
  end

  # Counts of packages by language
  # Returns hash[language][package] = count
  def self.package_summary
    results = {}
    by_lang = find_each
      .map {|notebook| [notebook.lang, notebook.notebook.packages]}
      .group_by {|lang, _packages| lang}

    by_lang.each do |lang, entries|
      results[lang] = entries
        .map(&:last)
        .flatten
        .group_by {|package| package}
        .map {|package, packages| [package, packages.size]}
        .to_h
    end

    results
  end
end
