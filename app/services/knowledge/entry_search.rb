# frozen_string_literal: true

module Knowledge
  class EntrySearch
    QUESTION_FILLERS = %w[qual quais que é eh o a os as um uma de do da dos das onde fica].freeze
    CHECKIN_TIME_QUESTIONS = [
      /\A\s*qual\s+(?:é\s+)?o\s+hor[aá]rio\s+(?:de|do)\s+check\s*-\s*in(?:\s+definido)?[?.!\s]*\z/i,
      /\A\s*qual\s+(?:é\s+)?hor[aá]rio\s+(?:de|do)\s+check\s*-\s*in(?:\s+definido)?[?.!\s]*\z/i,
      /\A\s*que\s+horas\s+(?:posso\s+fazer|é)\s+check\s*-\s*in[?.!\s]*\z/i
    ].freeze
    EARLY_ENTRY_QUESTIONS = [
      /\A\s*(?:posso|consigo|pode|dá\s+para)\s+(?:entrar|chegar)\s+mais\s+cedo[?.!\s]*\z/i
    ].freeze

    def self.call(scope, query:, limit: 5)
      new(scope, query, limit).call
    end

    def initialize(scope, query, limit)
      @scope = scope
      @query = query.to_s
      @limit = limit.to_i.clamp(1, 20)
    end

    def call
      candidates = [@query, normalized_query, *lexical_aliases].reject(&:blank?).uniq
      return @scope.none if candidates.empty?

      vector = "to_tsvector('portuguese', coalesce(title, '') || ' ' || coalesce(body, ''))"
      matches = candidates.map do |candidate|
        term = Arel::Nodes::NamedFunction.new('plainto_tsquery', [Arel::Nodes.build_quoted('portuguese'),
                                                                  Arel::Nodes.build_quoted(candidate)])
        Arel::Nodes::InfixOperation.new('@@', Arel.sql(vector), term)
      end
      relation = @scope.where(matches.reduce { |left, right| left.or(right) })

      relation.order(Arel.sql(ranking_expression(candidates, vector))).limit(@limit)
    end

    private

    def ranking_expression(candidates, vector)
      priority = candidates.each_with_index.map do |candidate, index|
        "WHEN #{vector} @@ plainto_tsquery('portuguese', #{@scope.klass.connection.quote(candidate)}) THEN #{index}"
      end.join(' ')
      ranking = candidates.map do |candidate|
        "ts_rank(#{vector}, plainto_tsquery('portuguese', #{@scope.klass.connection.quote(candidate)}))"
      end.join(' + ')
      "CASE #{priority} ELSE #{candidates.length} END ASC, (#{ranking}) DESC"
    end

    def normalized_query
      @query.gsub(/[[:punct:]]/, ' ').split
            .reject { |word| QUESTION_FILLERS.include?(word.downcase) }.join(' ')
    end

    def lexical_aliases
      aliases = []
      aliases << 'check-in' if CHECKIN_TIME_QUESTIONS.any? { |pattern| @query.match?(pattern) }
      aliases << 'entrada antecipada' if EARLY_ENTRY_QUESTIONS.any? { |pattern| @query.match?(pattern) }
      aliases
    end
  end
end
