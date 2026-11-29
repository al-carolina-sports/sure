require "test_helper"

class Assistant::Function::DeleteHoldingTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @recorder = Assistant::Function::RecordTrade.new(@user)
    @function = Assistant::Function::DeleteHolding.new(@user)
    @account = Account.create!(
      family: @user.family,
      owner: @user,
      name: "E*Trade",
      balance: 0,
      cash_balance: 0,
      currency: "USD",
      accountable: Investment.create!(subtype: "brokerage")
    )
    Security.stubs(:search_provider).returns([])
    @recorder.call(
      "account_id" => @account.id,
      "type" => "buy",
      "date" => Date.current.iso8601,
      "ticker" => "ANT",
      "security_name" => "Anthropic PBC Cl A",
      "qty" => 6,
      "price" => 15
    )
    @security = Security.find_by!(ticker: "ANT")
    @classification = FamilySecurityClassification.create!(family: @user.family, security: @security, category: "private_equity")
    @account.update!(allocation_category: "equity")
  end

  test "removes the position and its trades, then the balance no longer includes it" do
    assert_equal 6.to_d, @account.reload.current_holdings.find_by!(security: @security).qty

    result = nil
    assert_difference -> { @account.entries.trades.count }, -1 do
      result = @function.call("account_id" => @account.id, "ticker" => "ANT")
    end

    assert result[:success]
    assert result[:deleted]
    assert_equal 1, result[:trades_removed]
    assert_nil result[:holding]
    assert_nil @account.reload.current_holdings.find_by(security: @security)
    assert_equal 0, @account.holdings.where(security: @security).count
    assert_equal 0.to_d, @account.balance
    assert_equal "private_equity", @classification.reload.category
    assert_equal "equity", @account.allocation_category
    assert_equal "Anthropic PBC Cl A", @security.reload.name
  end

  test "a second delete and a dry run do not remove anything else" do
    preview = @function.call("account_id" => @account.id, "security_id" => @security.id, "dry_run" => true)
    assert preview[:dry_run]
    assert_equal 1, preview[:trades]
    assert_equal 1, @account.entries.trades.count

    @function.call("account_id" => @account.id, "holding_id" => @account.current_holdings.find_by!(security: @security).id)

    missing = @function.call("account_id" => @account.id, "ticker" => "ANT")
    assert_equal "holding_not_found", missing[:error]
    assert Security.exists?(@security.id)
  end

  test "rejects linked accounts and accounts outside the family" do
    item = SimplefinItem.create!(family: @user.family, name: "SF", access_url: "https://example.com/access")
    provider = SimplefinAccount.create!(
      simplefin_item: item, name: "SF Brokerage", account_id: "sf-delete",
      account_type: "investment", currency: "USD", current_balance: 0
    )
    AccountProvider.create!(account: @account, provider: provider)

    assert_equal "linked_account", @function.call("account_id" => @account.id, "ticker" => "ANT")[:error]
    assert_equal 1, @account.entries.trades.count

    other = Account.create!(
      family: users(:empty).family, owner: users(:empty), name: "Other brokerage",
      balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.create!(subtype: "brokerage")
    )
    assert_equal "account_not_found", @function.call("account_id" => other.id, "ticker" => "ANT")[:error]
    assert_equal "account_not_tradeable", @function.call("account_id" => accounts(:depository).id, "ticker" => "AAPL")[:error]
  end
end
