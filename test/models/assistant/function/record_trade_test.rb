require "test_helper"

class Assistant::Function::RecordTradeTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @function = Assistant::Function::RecordTrade.new(@user)
    @account = brokerage_account
  end

  test "buys shares of an existing security and rebuilds the holding and balance" do
    Security.expects(:search_provider).never

    result = nil
    assert_difference -> { @account.entries.trades.count }, 1 do
      assert_difference -> { @account.syncs.count }, 1 do
        result = @function.call(buy_params)
      end
    end

    assert result[:success]
    assert result[:created]
    assert_equal false, result[:security][:created]
    assert_equal securities(:aapl).id, result[:security][:id]
    assert_equal "Apple", result[:security][:name]

    entry = Entry.find(result[:trade][:entry_id])
    assert_equal "Trade", entry.entryable_type
    assert_equal "Buy", entry.trade.investment_activity_label
    assert_equal 10.to_d, entry.trade.qty
    assert_equal 20.to_d, entry.trade.price
    assert_equal 200.to_d, entry.amount
    assert entry.user_modified?
    assert_equal "Schwab lot 1", entry.notes

    # AAPL already has a market close, which values the holding. The trade's
    # price is what the cash leg uses, so the balance is the close minus the cost.
    holding = assert_position(qty: 10, price: 215)
    assert_equal holding.qty.to_s("F"), result[:holding][:quantity]
    assert_equal 1950.to_d, @account.balance
    assert_equal(-200.to_d, @account.cash_balance)
  end

  test "creates an offline security for an unknown ticker and keeps household classification untouched" do
    Security.stubs(:search_provider).returns([])
    @account.update!(allocation_category: "private_equity")

    result = @function.call(buy_params(
      "ticker" => "ANT",
      "security_name" => "Anthropic PBC Cl A",
      "qty" => 4,
      "price" => 25
    ))

    assert result[:success]
    assert result[:security][:created]
    assert result[:security][:offline]

    security = Security.find(result[:security][:id])
    assert_equal "ANT", security.ticker
    assert_equal "Anthropic PBC Cl A", security.name
    assert_equal 1, Security.where(ticker: "ANT").count
    assert_nil security.asset_class
    assert_not security.classification_locked
    assert_equal "private_equity", @account.reload.allocation_category

    classification = FamilySecurityClassification.create!(family: @user.family, security: security, category: "equity")
    @function.call(buy_params("ticker" => "ANT", "qty" => 1, "price" => 25))

    assert_equal "equity", classification.reload.category
    assert_equal "Anthropic PBC Cl A", security.reload.name
    assert_equal "private_equity", @account.reload.allocation_category
    assert_position(qty: 5, price: 25, ticker: "ANT")
  end

  test "a household classification still wins in the portfolio allocation" do
    Security.stubs(:search_provider).returns([])
    owner = users(:empty)
    account = brokerage_account(owner: owner, name: "Fidelity")
    account.update!(allocation_category: "private_equity")
    function = Assistant::Function::RecordTrade.new(owner)

    result = function.call(buy_params(
      "account_id" => account.id,
      "ticker" => "ANT",
      "security_name" => "Anthropic PBC Cl A",
      "qty" => 10,
      "price" => 25
    ))
    security = Security.find(result[:security][:id])
    FamilySecurityClassification.create!(family: owner.family, security: security, category: "equity")

    allocation = Portfolio::NetWorthAllocation.new(family: owner.family, user: owner)
    equity = allocation.segments.find { |slice| slice.id == "equity" }

    assert_equal 250.to_d, equity.amount.amount
    assert_nil allocation.segments.find { |slice| slice.id == "private_equity" }
  end

  test "sells shares and a dividend moves cash without changing the share count" do
    @function.call(buy_params("date" => Date.yesterday.iso8601, "qty" => 10, "price" => 20))

    sale = @function.call(buy_params("type" => "sell", "qty" => 4, "price" => 25, "notes" => nil))
    assert sale[:success]
    assert_equal(-4.to_d, Entry.find(sale[:trade][:entry_id]).trade.qty)
    assert_position(qty: 6, price: 215)
    assert_equal(-100.to_d, @account.cash_balance)
    assert_equal 1190.to_d, @account.balance

    dividend = @function.call(
      "account_id" => @account.id,
      "type" => "dividend",
      "date" => Date.current.iso8601,
      "ticker" => "AAPL",
      "amount" => 5
    )
    assert dividend[:success]
    assert_equal(-5.to_d, Entry.find(dividend[:trade][:entry_id]).amount)
    assert_position(qty: 6, price: 215)
    assert_equal(-95.to_d, @account.cash_balance)
  end

  test "reinvested dividends add shares" do
    @function.call(buy_params("date" => Date.yesterday.iso8601, "notes" => nil))

    result = @function.call(buy_params("type" => "reinvestment", "qty" => 2, "price" => 22, "notes" => nil))

    assert result[:success]
    assert_equal "Reinvestment", Entry.find(result[:trade][:entry_id]).trade.investment_activity_label
    assert_position(qty: 12, price: 215)
  end

  test "is idempotent for the same external id" do
    first = @function.call(buy_params("external_id" => "schwab-row-1", "source" => "schwab"))
    second = @function.call(buy_params("external_id" => "schwab-row-1", "source" => "schwab", "qty" => 99))

    assert second[:success]
    assert_equal false, second[:created]
    assert_equal first[:trade][:id], second[:trade][:id]
    assert_equal 1, @account.entries.trades.count
    assert_position(qty: 10, price: 215)
  end

  test "dry run writes nothing" do
    assert_no_difference [ "Entry.count", "Security.count", "Holding.count" ] do
      result = @function.call(buy_params("dry_run" => true))

      assert result[:success]
      assert result[:dry_run]
      assert_equal false, result[:security_will_be_created]
    end
  end

  test "stores a close for a private security on a self-hosted install and not on a managed one" do
    Security.stubs(:search_provider).returns([])
    params = buy_params("ticker" => "ANT", "security_name" => "Anthropic PBC Cl A", "qty" => 2, "price" => 25.5)

    Rails.configuration.stubs(:app_mode).returns("managed".inquiry)
    assert_no_difference "Security::Price.count" do
      managed = @function.call(params)
      assert managed[:success]
    end
    assert_position(qty: 2, price: 25.5, ticker: "ANT")

    @account.entries.trades.destroy_all
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    assert_difference "Security::Price.count", 1 do
      hosted = @function.call(params.merge("external_id" => "ant-1"))
      assert hosted[:success]
    end
    assert_equal 25.5.to_d, Security.find_by!(ticker: "ANT").prices.pick(:price)
  end

  test "rejects a sale larger than the shares held" do
    @function.call(buy_params("qty" => 2, "price" => 10))

    result = @function.call(buy_params("type" => "sell", "qty" => 5, "price" => 10))

    assert_not result[:success]
    assert_equal "insufficient_quantity", result[:error]
    assert_equal 1, @account.entries.trades.count
  end

  test "rejects a depository account, a crypto wallet, and accounts the user cannot write" do
    depository = @function.call(buy_params("account_id" => accounts(:depository).id))
    assert_equal "account_not_tradeable", depository[:error]

    wallet = brokerage_account(name: "Cold wallet", accountable: Crypto.create!(subtype: "wallet"))
    wallet_result = @function.call(buy_params("account_id" => wallet.id))
    assert_equal "account_not_tradeable", wallet_result[:error]

    readonly = Assistant::Function::RecordTrade.new(users(:family_member)).call(buy_params)
    assert_equal "account_not_found", readonly[:error]

    cross_family = Assistant::Function::RecordTrade.new(users(:empty)).call(buy_params)
    assert_equal "account_not_found", cross_family[:error]
    assert_equal 0, @account.entries.trades.count
  end

  test "a full-control share can record a trade" do
    AccountShare.create!(account: @account, user: users(:family_member), permission: "full_control")

    result = Assistant::Function::RecordTrade.new(users(:family_member)).call(buy_params)

    assert result[:success]
    assert_equal @account.id, Entry.find(result[:trade][:entry_id]).account_id
  end

  test "a linked account keeps the trade and does not treat the provider position as editable" do
    link_provider(@account)

    result = @function.call(buy_params)

    assert result[:success]
    assert_match(/linked to a provider/, result[:warning])
    assert Entry.find(result[:trade][:entry_id]).user_modified?
    assert_nil result[:holding]
  end

  test "rejects invalid dates, amounts, currency, and type" do
    assert_equal "invalid_date", @function.call(buy_params("date" => "March 1"))[:error]
    assert_equal "invalid_date", @function.call(buy_params("date" => Date.tomorrow.iso8601))[:error]
    assert_equal "invalid_quantity", @function.call(buy_params("qty" => 0))[:error]
    assert_equal "invalid_price", @function.call(buy_params("price" => -1))[:error]
    assert_equal "invalid_currency", @function.call(buy_params("currency" => "ABC"))[:error]
    assert_equal "invalid_type", @function.call(buy_params("type" => "deposit"))[:error]
    assert_equal "invalid_amount", @function.call(buy_params("type" => "dividend", "amount" => 0))[:error]
    assert_equal 0, @account.entries.count
  end

  private
    def brokerage_account(owner: @user, name: "Schwab", accountable: Investment.create!(subtype: "brokerage"))
      Account.create!(
        family: owner.family,
        owner: owner,
        name: name,
        balance: 0,
        cash_balance: 0,
        currency: "USD",
        accountable: accountable
      )
    end

    def buy_params(overrides = {})
      {
        "account_id" => @account.id,
        "type" => "buy",
        "date" => Date.current.iso8601,
        "ticker" => "AAPL",
        "qty" => 10,
        "price" => 20,
        "notes" => "Schwab lot 1"
      }.merge(overrides)
    end

    def assert_position(qty:, price:, ticker: "AAPL")
      @account.reload
      holding = @account.current_holdings.find_by!(security: Security.find_by!(ticker: ticker))
      assert_equal qty.to_d, holding.qty
      assert_equal price.to_d, holding.price
      assert_equal (qty.to_d * price.to_d).round(4), holding.amount
      assert_in_delta @account.balance.to_d, @account.cash_balance.to_d + holding.amount.to_d, 0.01
      holding
    end

    def link_provider(account)
      item = SimplefinItem.create!(family: account.family, name: "SF", access_url: "https://example.com/access")
      provider = SimplefinAccount.create!(
        simplefin_item: item,
        name: "SF Brokerage",
        account_id: "sf-#{account.id}",
        account_type: "investment",
        currency: "USD",
        current_balance: 0
      )
      AccountProvider.create!(account: account, provider: provider)
    end
end
