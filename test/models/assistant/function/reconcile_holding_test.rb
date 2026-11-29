require "test_helper"

class Assistant::Function::ReconcileHoldingTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @function = Assistant::Function::ReconcileHolding.new(@user)
    @account = Account.create!(
      family: @user.family,
      owner: @user,
      name: "Fidelity",
      balance: 0,
      cash_balance: 0,
      currency: "USD",
      accountable: Investment.create!(subtype: "brokerage")
    )
    Security.stubs(:search_provider).returns([])
  end

  test "opens a position at the target quantity and price" do
    result = @function.call(params("ticker" => "ANT", "security_name" => "Anthropic PBC Cl A", "quantity" => 8, "price" => 12.5))

    assert result[:success]
    assert result[:adjusted]
    assert result[:security][:created]
    assert_equal "Anthropic PBC Cl A", Security.find_by!(ticker: "ANT").name
    assert_equal "8.0", result[:quantity]
    assert_equal "0.0", result[:quantity_before]

    holding = current_holding("ANT")
    assert_equal 8.to_d, holding.qty
    assert_equal 12.5.to_d, holding.price
    assert_equal 100.to_d, holding.amount
    assert_equal 0.to_d, @account.reload.balance
    assert_equal(-100.to_d, @account.cash_balance)
  end

  test "buys or sells the difference and a second call with the same quantity books nothing" do
    @function.call(params("quantity" => 10, "price" => 20))

    increase = @function.call(params("quantity" => 15, "price" => 22, "date" => Date.current.iso8601))
    assert increase[:adjusted]
    assert_equal "5.0", increase.dig(:trade, :qty).to_d.abs.to_s("F")
    assert_equal 15.to_d, current_holding.qty

    same = @function.call(params("quantity" => 15, "price" => 22))
    assert same[:success]
    assert_not same[:adjusted]
    assert_nil same[:trade]
    assert_equal 2, @account.entries.trades.count
    assert_equal 15.to_d, current_holding.qty
  end

  test "locks a per-share cost and a later rebuild keeps it" do
    @function.call(params("ticker" => "ANT", "quantity" => 10, "price" => 20))

    result = @function.call(params("ticker" => "ANT", "quantity" => 10, "cost_basis" => 15))

    assert result[:success]
    assert result[:cost_basis_locked]
    assert_not result[:adjusted]
    holding = current_holding("ANT")
    assert_equal 15.to_d, holding.cost_basis
    assert holding.cost_basis_locked?
    assert_equal "manual", holding.cost_basis_source
    assert_equal 10.to_d, holding.qty

    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    holding = current_holding("ANT")
    assert_equal 15.to_d, holding.cost_basis
    assert holding.cost_basis_locked?
    assert_equal 10.to_d, holding.qty
    assert_equal 200.to_d, holding.amount
  end

  test "zero closes the position and leaves the security and its classification" do
    @function.call(params("ticker" => "ANT", "security_name" => "Anthropic PBC Cl A", "quantity" => 4, "price" => 10))
    security = Security.find_by!(ticker: "ANT")
    classification = FamilySecurityClassification.create!(family: @user.family, security: security, category: "private_equity")
    @account.update!(allocation_category: "equity")

    result = @function.call(params("ticker" => "ANT", "quantity" => 0, "price" => 12))

    assert result[:success]
    assert result[:adjusted]
    assert_nil current_holding("ANT")
    assert_equal 0, @account.trades.where(security: security).sum(:qty)
    assert_equal 8.to_d, @account.reload.balance
    assert_equal "private_equity", classification.reload.category
    assert_equal "equity", @account.allocation_category
    assert Security.exists?(security.id)
  end

  test "does not create a security when the target is zero and nothing is held" do
    assert_no_difference "Security.count" do
      result = @function.call(params("ticker" => "MISSING", "quantity" => 0))

      assert result[:success]
      assert_not result[:adjusted]
    end
  end

  test "external id returns the original adjustment" do
    first = @function.call(params("quantity" => 3, "price" => 10, "external_id" => "stmt-1"))
    second = @function.call(params("quantity" => 9, "price" => 10, "external_id" => "stmt-1"))

    assert_equal false, second[:adjusted]
    assert_equal first[:trade][:id], second[:trade][:id]
    assert_equal 3.to_d, current_holding.qty
  end

  test "dry run does not write" do
    assert_no_difference [ "Entry.count", "Security.count" ] do
      result = @function.call(params("ticker" => "ANT", "quantity" => 5, "price" => 10, "dry_run" => true))

      assert result[:success]
      assert result[:dry_run]
      assert result[:security_will_be_created]
      assert_equal "buy", result[:adjustment]
    end
  end

  test "rejects linked accounts, other account types, and other families" do
    item = SimplefinItem.create!(family: @user.family, name: "SF", access_url: "https://example.com/access")
    provider = SimplefinAccount.create!(
      simplefin_item: item, name: "SF Brokerage", account_id: "sf-reconcile",
      account_type: "investment", currency: "USD", current_balance: 0
    )
    AccountProvider.create!(account: @account, provider: provider)

    linked = @function.call(params)
    assert_equal "linked_account", linked[:error]

    depository = @function.call(params("account_id" => accounts(:depository).id))
    assert_equal "account_not_tradeable", depository[:error]

    foreign = Assistant::Function::ReconcileHolding.new(users(:empty)).call(params)
    assert_equal "account_not_found", foreign[:error]
    assert_equal 0, @account.entries.trades.count
  end

  test "rejects a change that has no price and a bad quantity" do
    assert_equal "invalid_price", @function.call(params("ticker" => "ANT", "quantity" => 1, "price" => nil))[:error]
    assert_equal "invalid_quantity", @function.call(params("quantity" => -2))[:error]
    assert_equal "invalid_date", @function.call(params("date" => Date.tomorrow.iso8601))[:error]
    assert_equal 0, Entry.where(account: @account).count
  end

  test "uses cost basis as the buy price when no execution price is given" do
    result = @function.call(params("ticker" => "ANT", "quantity" => 2, "price" => nil, "cost_basis" => 40))

    assert result[:success]
    assert_equal 40.to_d, Entry.find(result[:trade][:entry_id]).trade.price
    assert_equal 40.to_d, current_holding("ANT").cost_basis
    assert current_holding("ANT").cost_basis_locked?
  end

  private
    def params(overrides = {})
      {
        "account_id" => @account.id,
        "ticker" => "AAPL",
        "quantity" => 10,
        "price" => 20
      }.merge(overrides)
    end

    def current_holding(ticker = "AAPL")
      @account.reload.current_holdings.find_by(security: Security.find_by!(ticker: ticker))
    end
end
