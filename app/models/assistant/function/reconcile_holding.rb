# frozen_string_literal: true

# Sets the share count of one security on a manual investment account as of a
# date. The difference from the trades already booked is recorded as a buy or
# a sell, then holdings and the account balance are rebuilt. A per-share cost
# is locked the same way the holdings editor locks one.
class Assistant::Function::ReconcileHolding < Assistant::Function
  include Assistant::Function::InvestmentSupport

  class << self
    def name
      "reconcile_holding"
    end

    def description
      <<~INSTRUCTIONS
        Sets how many shares of a security a manual investment account (or a
        manual crypto exchange) holds as of a date, and optionally the per-share
        cost and price.

        The account's trades stay the source of the share count. This books the
        difference between the shares already recorded on or before that date
        and `quantity`: a buy when the account is short of the target, a sell
        when it has too many. Quantity 0 closes the position. Trades dated
        after `date` still apply, so pass today (or omit `date`) to set the
        position the portfolio shows now.

        Use this after a 90-day brokerage export that does not contain the
        shares bought before the file starts. `price` is the execution price of
        the adjusting trade. When it is omitted, a new or larger position uses
        `cost_basis`, and a reduction uses the price the position already has.
        `cost_basis` is the per-share cost the holdings editor stores and locks.
        On a self-hosted install, `price` for a private security only this
        household holds is also stored as its close.
        Zero is allowed (a gift). It does not change a household's security
        classification or the account's allocation category.

        An unknown ticker is created as an offline security. Pass security_name
        to name it, for example ticker "ANT" and security_name "Anthropic PBC
        Cl A". Linked accounts are rejected: their provider owns the positions.
        Calling again with the same quantity books nothing. Pass external_id to
        make a retry return the adjusting trade instead of booking another, and
        dry_run to preview the adjustment.

        ```
        reconcile_holding({
          account_id: "abc123-...",
          ticker: "ANT",
          security_name: "Anthropic PBC Cl A",
          quantity: 100,
          price: 25.5,
          cost_basis: 20,
          date: "2026-11-28"
        })
        ```
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: %w[account_id quantity],
      properties: {
        account_id: {
          type: "string",
          description: "Manual investment account or crypto exchange ID from get_accounts. The user must own it or have full control."
        },
        quantity: {
          type: "number",
          description: "Share count the account should hold at the end of `date`. Zero closes the position. Must be zero or positive."
        },
        date: {
          type: "string",
          description: "Date the share count applies to (YYYY-MM-DD). Defaults to today. Not in the future. Trades after this date still change the later position."
        },
        ticker: {
          type: "string",
          description: "Ticker symbol, or TICKER|EXCHANGE. Required unless security_id or holding_id is passed. Created offline when Sure has no match."
        },
        security_id: {
          type: "string",
          description: "Existing security ID. Use this instead of ticker when you already have one."
        },
        holding_id: {
          type: "string",
          description: "A holding ID on this account. Identifies the security to reconcile."
        },
        security_name: {
          type: "string",
          description: "Display name stored only when the security has none, such as \"Anthropic PBC Cl A\" for ticker ANT."
        },
        exchange_operating_mic: {
          type: "string",
          description: "Optional exchange operating MIC. Ignored when ticker already includes one."
        },
        price: {
          type: "number",
          description: "Execution price of the adjusting trade. For an offline security this household alone holds, it is also stored as the close."
        },
        cost_basis: {
          type: "number",
          description: "Per-share cost to lock on the position, including zero. When price is omitted, a buy uses this as its execution price."
        },
        currency: {
          type: "string",
          description: "ISO 4217 code for the adjusting trade. Defaults to the account currency."
        },
        fee: {
          type: "number",
          description: "Commission on the adjusting trade. Zero when omitted."
        },
        notes: {
          type: "string",
          description: "Note stored on the adjusting trade. A short reconciliation note is used when this is omitted."
        },
        external_id: {
          type: "string",
          description: "Optional stable id for the adjusting trade. A repeat call returns that trade instead of booking another adjustment."
        },
        source: {
          type: "string",
          description: "Optional provenance label paired with external_id. Defaults to \"mcp\"."
        },
        dry_run: {
          type: "boolean",
          description: "Describe the adjustment without writing it. Defaults to false."
        }
      }
    )
  end

  def call(params = {})
    account = find_writable_account(params["account_id"])
    rejection = require_trade_account(account) || require_manual_account(account)
    return rejection if rejection

    target = parse_decimal(params["quantity"])
    return error("invalid_quantity", "quantity must be zero or a positive number.") unless target && target >= 0

    date = params["date"].present? ? parse_iso_date(params["date"]) : Date.current
    return error("invalid_date", "date must be YYYY-MM-DD and cannot be in the future.") unless date
    return error("invalid_date", "date cannot be in the future.") if date > Date.current

    currency = resolve_currency(account, params["currency"])
    return currency if failure?(currency)

    fee = parse_fee(params["fee"])
    return fee if failure?(fee)

    price = parse_optional_price(params["price"])
    return price if failure?(price)

    cost_basis = parse_optional_cost_basis(params["cost_basis"])
    return cost_basis if failure?(cost_basis)

    if dry_run?(params)
      security, = resolve_security(params, account: account, create: false)
      return security if failure?(security)

      return preview(account, security, target, date, price, cost_basis, currency)
    end

    booked = nil
    account.with_lock do
      existing = existing_idempotent_entry(account, params)
      if existing
        booked = existing_result(account, existing)
        next
      end

      security, created = resolve_security(params, account: account, create: target.positive?)
      if failure?(security)
        booked = security
        next
      end
      if security.nil?
        booked = { already_clear: true }
        next
      end

      before = quantity_held(account, security, date)
      delta = target - before
      execution = execution_price(account, security, date, delta, price, cost_basis)
      if delta.nonzero? && execution.nil?
        booked = error(
          "invalid_price",
          "price (or cost_basis, for a buy) is required to change #{security.ticker} from #{format_quantity(before)} to #{format_quantity(target)} shares."
        )
        next
      end

      entry = nil
      if delta.nonzero?
        entry = book_trade(
          account: account,
          type: delta.positive? ? "buy" : "sell",
          date: date,
          security: security,
          currency: currency,
          qty: delta.abs,
          price: execution,
          fee: fee,
          notes: params["notes"].presence || "Reconciled #{security.ticker} to #{format_quantity(target)} shares as of #{date.iso8601}.",
          external_id: params["external_id"],
          source: params["source"]
        )
        unless entry&.persisted?
          booked = error("validation_failed", entry&.errors&.full_messages&.join("; ").presence || "The adjusting trade could not be recorded.")
          next
        end
        entry.mark_user_modified!
      end

      booked = { entry: entry, security: security, created: created, before: before, delta: delta, execution: execution }
    end

    return booked if booked.key?(:success)
    return clear_response(account, target, date) if booked[:already_clear]

    finish_reconciliation(account, booked, date, price, cost_basis, currency, target)
  end

  private
    def parse_fee(value)
      return 0 if value.nil? || value.to_s.strip.empty?

      fee = parse_decimal(value)
      return error("invalid_fee", "fee must be zero or a positive number.") unless fee && fee >= 0

      fee
    end

    def parse_optional_price(value)
      return nil if value.nil? || value.to_s.strip.empty?

      price = parse_decimal(value)
      return error("invalid_price", "price must be a positive number.") unless price&.positive?

      price
    end

    def parse_optional_cost_basis(value)
      return nil if value.nil? || value.to_s.strip.empty?

      cost = parse_decimal(value)
      return error("invalid_cost_basis", "cost_basis must be zero or a positive number.") unless cost && cost >= 0

      cost
    end

    def execution_price(account, security, date, delta, price, cost_basis)
      return price if price
      return nil if delta.zero?
      return cost_basis if delta.positive? && cost_basis&.positive?
      return reference_price(account, security, date) if delta.negative?

      nil
    end

    def preview(account, security, target, date, price, cost_basis, currency)
      before = security ? quantity_held(account, security, date) : 0.to_d
      delta = target - before
      execution = security ? execution_price(account, security, date, delta, price, cost_basis) : (price || cost_basis)

      {
        success: true,
        dry_run: true,
        account: serialize_account(account),
        date: date.iso8601,
        currency: currency,
        quantity_before: decimal_to_s(before),
        quantity: decimal_to_s(target),
        adjustment: delta.zero? ? nil : (delta.positive? ? "buy" : "sell"),
        adjustment_quantity: delta.zero? ? nil : decimal_to_s(delta.abs),
        price: execution && decimal_to_s(execution),
        security_will_be_created: security.nil? && target.positive?,
        security: security && serialize_security(security, created: false),
        message: preview_message(delta, execution)
      }
    end

    def preview_message(delta, execution)
      return "Dry run only. A price is required before this share count can be recorded." if delta.nonzero? && execution.nil?

      "Dry run only. No holding was changed."
    end

    def clear_response(account, target, date)
      {
        success: true,
        adjusted: false,
        quantity_before: decimal_to_s(0),
        quantity: decimal_to_s(target),
        trade: nil,
        holding: nil,
        cost_basis_locked: false,
        account: serialize_account(account),
        message: "No position to reconcile on #{date.iso8601}."
      }
    end

    def existing_result(account, entry)
      return error("idempotency_conflict", "external_id already belongs to an entry that is not a trade.") unless entry.entryable_type == "Trade"

      {
        success: true,
        adjusted: false,
        trade: serialize_trade(entry),
        holding: serialize_holding(current_holding_for(account, entry.entryable.security)),
        account: serialize_account(account),
        message: "An adjustment with this external_id already exists; returned it without booking another."
      }
    end

    def finish_reconciliation(account, booked, date, price, cost_basis, currency, target)
      security = booked[:security]
      warnings = []
      if price&.positive?
        recorded = remember_price!(security, account, date, price, currency)
        warnings << "The close was not stored (#{recorded[:reason]})." if recorded[:reason].present?
      end

      warnings << materialize_now!(account)
      locked = lock_cost_basis!(account, security, date, cost_basis)
      warnings << enqueue_sync!(account)

      holding = current_holding_for(account.reload, security)
      response = {
        success: true,
        adjusted: booked[:entry].present?,
        quantity_before: decimal_to_s(booked[:before]),
        quantity: decimal_to_s(target),
        trade: booked[:entry] && serialize_trade(booked[:entry]),
        security: serialize_security(security, created: booked[:created]),
        holding: serialize_holding(holding),
        cost_basis_locked: locked,
        account: serialize_account(account),
        message: reconciliation_message(security, booked, target, holding)
      }
      warnings.compact_blank.each { |warning| response = append_warning(response, warning) }
      response
    end

    def reconciliation_message(security, booked, target, holding)
      change = if booked[:delta].zero?
        "#{security.ticker} was already #{format_quantity(target)} shares"
      elsif booked[:delta].positive?
        "bought #{format_quantity(booked[:delta])} shares of #{security.ticker}"
      else
        "sold #{format_quantity(booked[:delta].abs)} shares of #{security.ticker}"
      end
      message = "Reconciled #{security.ticker} to #{format_quantity(target)} shares (#{change})."
      return "#{message} The position is closed." unless holding

      "#{message} It is now #{format_quantity(holding.qty)} shares worth #{decimal_to_s(holding.amount)} #{holding.currency}."
    end
end
