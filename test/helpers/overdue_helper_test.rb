# frozen_string_literal: true

require 'test_helper'

# decidim-reporting_proposals raised for a proposal that has a state but no answered_at: grace_period_evaluating? compared the time
# with nil and time_elapsed_to_answer passed nil to distance_of_time_in_words. The serializer (export, OpenDataJob) and the admin list
# use these helpers (decidim.swiss#228).
class OverdueHelperTest < ActiveSupport::TestCase
  Settings = Struct.new(:evaluating_proposals_overdue, :unanswered_proposals_overdue)
  Component = Struct.new(:settings)
  Proposal = Struct.new(:evaluating, :answered_at, :published_at, :created_at, :component) do
    def evaluating? = evaluating
    def answered? = answered_at.present?
  end

  # The module the serializer and the admin views include, with the module's own methods
  class Helper
    include Decidim::Proposals::Admin::ProposalsHelper
  end

  def proposal(evaluating: true, answered_at: nil)
    Proposal.new(evaluating, answered_at, 30.days.ago, 30.days.ago, Component.new(Settings.new(5, 5)))
  end

  setup { @helper = Helper.new }

  test 'a proposal with a state but no answered_at is not in an evaluation period' do
    assert_not @helper.grace_period_evaluating?(proposal(answered_at: nil))
  end

  test 'a proposal answered inside the evaluation period still is' do
    assert @helper.grace_period_evaluating?(proposal(answered_at: 1.day.ago))
  end

  test 'a proposal answered longer ago than the evaluation period is not' do
    assert_not @helper.grace_period_evaluating?(proposal(answered_at: 10.days.ago))
  end

  test 'a proposal that is not evaluating is not in an evaluation period' do
    assert_not @helper.grace_period_evaluating?(proposal(evaluating: false, answered_at: 1.day.ago))
  end

  test 'the elapsed time to the answer is empty without answered_at and a text with it' do
    assert_nil @helper.time_elapsed_to_answer(proposal(answered_at: nil))
    assert_predicate @helper.time_elapsed_to_answer(proposal(answered_at: 1.day.ago)), :present?
  end
end
