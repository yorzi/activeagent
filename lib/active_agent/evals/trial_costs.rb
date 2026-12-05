# frozen_string_literal: true

module ActiveAgent
  module Evals
    # Summarize the trials for one model in a scenario. Missing amounts make
    # a known subtotal a lower bound. An entirely unpriced cohort stays nil.
    module TrialCosts
      def self.sum(trials)
        return trials.first if trials.one?

        costs = trials.filter_map { |trial| trial["cost"] }
        judges = trials.filter_map { |trial| trial["judge_cost"] }
        sources = trials.map { |trial| trial["cost_source"] }
        source = if costs.empty?
          "unpriced"
        elsif costs.size < trials.size || sources.include?("estimated")
          "estimated"
        elsif sources.all?("no_usage")
          "no_usage"
        else
          "reported"
        end

        { "cost" => costs.empty? ? nil : costs.sum.to_f.round(6),
          "judge_cost" => judges.empty? ? nil : judges.sum.to_f.round(6),
          "cost_source" => source }
      end
    end
  end
end
