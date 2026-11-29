# frozen_string_literal: true

# Shared account, security, and balance-sync helpers for the investment MCP
# tools. Writes stay on accounts the user can write to (owner or full control),
# the same gate as create_transaction and the holdings pages.
#
# Holdings and the account balance are not edited in place. A trade is the
# source of share count, and Balance::Materializer (the account sync) rebuilds
# holdings and cash from those trades. These helpers do that rebuild in the
# request so the tool's reply and the next page load agree, then enqueue the
# normal sync so an open browser refreshes.
module Assistant::Function::InvestmentSupport
  QUANTITY_TRADE_TYPES = %w[buy sell reinvestment sweep_in sweep_out].freeze
  SELL_TRADE_TYPES = %w[sell sweep_out].freeze

  private
    def find_writable_account(account_id)
      return nil unless valid_uuid?(account_id.to_s)

      family.accounts.writable_by(user).find_by(id: account_id)
    end

    def require_trade_account(account)
      return error("account_not_found", "No account found with that ID that this user can write to.") unless account
      return nil if account.supports_trades?

      error(
        "account_not_tradeable",
        "Trades and holdings can only be recorded on an investment account or a crypto exchange."
      )
    end

    # A linked account's positions are rebuilt from the provider. Setting an
    # absolute share count, or deleting the position, would be undone on the
    # next sync. Recording a single trade is still allowed: it is marked as
    # edited so the provider does not overwrite that entry.
    def require_manual_account(account)
      return nil unless account.linked?

      error(
        "linked_account",
        "#{account.name} is synced from a provider, which owns its holdings. " \
        "Record a trade on it when you need to add one activity. Reconciling or deleting a holding is only available on a manual account."
      )
    end

    def resolve_security(params, account:, create:)
      name_error = security_name_error(params["security_name"])
      return name_error if name_error

      if params["holding_id"].present?
        holding = find_account_holding(account, params["holding_id"])
        return holding if failure?(holding)

        return finish_security(holding.security, params, created: false)
      end

      if params["security_id"].present?
        return error("invalid_security_id", "security_id must be a UUID.") unless valid_uuid?(params["security_id"].to_s)

        security = Security.find_by(id: params["security_id"])
        return error("security_not_found", "No security found with that ID.") unless security

        return finish_security(security, params, created: false)
      end

      symbol, exchange = security_symbol(params)
      return error("security_required", "Pass ticker, security_id, or holding_id.") if symbol.blank?

      unless create
        found = Security.find_by_ticker_and_exchange(ticker: symbol, exchange_operating_mic: exchange)
        return [ nil, false ] unless found
        return error("cash_security", "Cash positions are not traded through this tool.") if found.cash?

        return [ found, false ]
      end

      begin
        security = Security::Resolver.new(symbol, exchange_operating_mic: exchange).resolve
      rescue ActiveRecord::RecordNotUnique
        security = Security.find_by_ticker_and_exchange(ticker: symbol, exchange_operating_mic: exchange)
      end
      return error("security_unresolved", "Could not resolve ticker #{symbol}.") unless security

      finish_security(security, params, created: security.previously_new_record?)
    rescue ArgumentError => e
      error("security_unresolved", e.message)
    end

    def finish_security(security, params, created:)
      return error("cash_security", "Cash positions are not traded through this tool.") if security.cash?

      assign_security_name!(security, params["security_name"])
      [ security, created ]
    end

    def security_symbol(params)
      parsed = Security.parse_combobox_id(params["ticker"].to_s.strip)
      exchange = params["exchange_operating_mic"].to_s.strip.presence || parsed[:exchange_operating_mic]
      [ parsed[:ticker].presence, exchange ]
    end

    def security_name_error(name)
      return nil if name.blank?
      return nil unless name.to_s.length > 255

      error("invalid_security_name", "security_name must be 255 characters or fewer.")
    end

    # A blank name is filled in for a security this call just created or found
    # unnamed. An existing name is left alone, and the household's
    # classification override is never written from here.
    def assign_security_name!(security, name)
      cleaned = name.to_s.strip
      return if cleaned.blank? || security.name.present?

      security.update!(name: cleaned)
    end

    def find_account_holding(account, holding_id)
      return error("invalid_holding_id", "holding_id must be a UUID.") unless valid_uuid?(holding_id.to_s)

      holding = account.holdings.find_by(id: holding_id)
      return error("holding_not_found", "No holding with that ID on this account.") unless holding

      holding
    end

    def existing_idempotent_entry(account, params)
      external_id = params["external_id"].to_s.strip
      return nil if external_id.blank?

      source = params["source"].to_s.strip.presence || "mcp"
      account.entries.find_by(external_id: external_id, source: source)
    end

    def quantity_held(account, security, date)
      Trade.joins(:entry)
        .where(security_id: security.id, entries: { account_id: account.id, date: ..date })
        .sum(:qty)
        .to_d
    end

    def reference_price(account, security, date)
      holding_price = account.holdings.where(security: security, date: ..date).order(date: :desc).pick(:price)
      return holding_price.to_d if holding_price.present? && holding_price.to_d.positive?

      Trade.joins(:entry)
        .where(security: security, entries: { account_id: account.id, date: ..date })
        .where("trades.price > 0")
        .order("entries.date DESC, entries.created_at DESC")
        .pick(:price)
        &.to_d
    end

    # A private, untracked ticker has no provider close. The price the caller
    # states is stored as that security's close so the holding is valued at it.
    # The price table is shared by every family, so a security another household
    # already holds is left alone.
    def remember_price!(security, account, date, price, currency)
      # Closes live on the shared security, so the prices API only accepts them
      # on a self-hosted install. Everywhere else the trade price still values
      # this account's holding.
      return { recorded: false } unless Rails.configuration.app_mode.self_hosted?
      return { recorded: false } unless untracked_security?(security)
      return { recorded: false, reason: "shared_security" } unless family_private_security?(security)

      stored = price.to_d.round(4)
      return { recorded: false, reason: "non_positive" } unless stored.positive?

      security.import_manual_prices!(
        [ { "date" => date.iso8601, "price" => stored.to_s("F"), "currency" => currency } ],
        accounts: Account.where(id: account.id)
      )
      { recorded: true, price: stored }
    rescue Security::ManualPriceImport::Invalid => e
      { recorded: false, reason: e.message }
    end

    def untracked_security?(security)
      security.offline? && security.offline_reason.blank? && security.price_provider.blank?
    end

    def family_private_security?(security)
      account_ids = family.accounts.select(:id)
      return false if Holding.where(security: security).where.not(account_id: account_ids).exists?
      return false if Trade.joins(:entry).where(security: security).where.not(entries: { account_id: account_ids }).exists?

      true
    end

    # Locks the per-share cost the holdings editor stores, on every snapshot
    # from the as-of date forward. Later syncs keep a locked row and value a
    # brand-new day from trades.
    def lock_cost_basis!(account, security, date, cost_basis)
      return false if cost_basis.nil?

      locked = false
      account.holdings.where(security: security, date: date..).find_each do |holding|
        next unless holding.qty.positive?

        holding.set_manual_cost_basis!(cost_basis)
        locked = true
      end
      locked
    end

    def materialize_now!(account)
      return nil if account.linked?

      Balance::Materializer.new(account, strategy: :forward).materialize_balances
      account.reload
      nil
    rescue StandardError => e
      Rails.logger.error("Investment MCP balance sync failed for account #{account.id}: #{e.class} - #{e.message}")
      "The change was saved, but holdings and balances could not be recalculated immediately (#{e.class}). They will update when the account sync finishes."
    end

    def enqueue_sync!(account)
      account.sync_later
      nil
    rescue StandardError => e
      "The change was saved, but the account sync could not be enqueued (#{e.class})."
    end

    def current_holding_for(account, security)
      account.current_holdings.find_by(security_id: security.id)
    end

    def book_trade(account:, type:, date:, security:, currency:, qty: nil, price: nil, amount: nil, fee: 0, notes: nil, external_id: nil, source: nil)
      Trade::CreateForm.new(
        account: account,
        type: type,
        date: date,
        currency: currency,
        qty: qty,
        price: price,
        amount: amount,
        fee: fee,
        ticker: security.ticker,
        resolved_security: security,
        notes: notes,
        external_id: external_id,
        source: source,
        skip_sync: true
      ).create
    end

    def serialize_trade(entry)
      trade = entry.entryable
      security = trade.security
      {
        id: trade.id,
        entry_id: entry.id,
        name: entry.name,
        date: entry.date.iso8601,
        type: trade.investment_activity_label.to_s.downcase.tr(" ", "_"),
        investment_activity_label: trade.investment_activity_label,
        qty: decimal_to_s(trade.qty),
        price: decimal_to_s(trade.price),
        fee: decimal_to_s(trade.fee),
        amount: decimal_to_s(entry.amount),
        currency: entry.currency,
        notes: entry.notes,
        ticker: security&.ticker,
        security_id: trade.security_id,
        security_name: security&.name
      }
    end

    def serialize_holding(holding)
      return nil unless holding

      {
        id: holding.id,
        date: holding.date.iso8601,
        ticker: holding.ticker,
        security_id: holding.security_id,
        quantity: decimal_to_s(holding.qty),
        price: decimal_to_s(holding.price),
        amount: decimal_to_s(holding.amount),
        currency: holding.currency,
        cost_basis: holding.cost_basis && decimal_to_s(holding.cost_basis),
        cost_basis_source: holding.cost_basis_source,
        cost_basis_locked: holding.cost_basis_locked?
      }
    end

    def serialize_account(account)
      {
        id: account.id,
        name: account.name,
        currency: account.currency,
        balance: decimal_to_s(account.balance),
        cash_balance: decimal_to_s(account.cash_balance),
        linked: account.linked?
      }
    end

    def serialize_security(security, created:)
      {
        id: security.id,
        ticker: security.ticker,
        name: security.name,
        exchange_operating_mic: security.exchange_operating_mic,
        offline: security.offline?,
        created: created
      }
    end

    def dry_run?(params)
      ActiveModel::Type::Boolean.new.cast(params["dry_run"])
    end

    def resolve_currency(account, value)
      code = (value.to_s.strip.presence || account.currency).upcase
      return error("invalid_currency", "currency must be a valid ISO 4217 code.") unless valid_currency?(code)

      code
    end

    def valid_currency?(code)
      Money::Currency.new(code)
      true
    rescue Money::Currency::UnknownCurrencyError, ArgumentError
      false
    end

    def parse_iso_date(value)
      return nil if value.blank?
      return nil unless value.to_s.match?(/\A\d{4}-\d{2}-\d{2}\z/)

      Date.iso8601(value.to_s)
    rescue ArgumentError, Date::Error
      nil
    end

    def parse_decimal(value)
      return nil if value.nil? || value.to_s.strip.empty?

      number = BigDecimal(value.to_s)
      return nil unless number.finite?

      number
    rescue ArgumentError, TypeError
      nil
    end

    def decimal_to_s(value)
      return nil if value.nil?

      value.to_d.to_s("F")
    end

    def format_quantity(value)
      decimal_to_s(value).sub(/\.0+\z/, "").sub(/(\.\d*?)0+\z/, "\\1")
    end

    def append_warning(response, warning)
      return response if warning.blank?

      response.merge(warning: [ response[:warning], warning ].compact.join(" "))
    end

    def failure?(value)
      value.is_a?(Hash) && value[:success] == false
    end

    def error(key, message)
      { success: false, error: key, message: message }
    end
end
