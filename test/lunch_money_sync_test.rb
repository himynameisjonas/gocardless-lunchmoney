require "json"
require "logger"
require "sequel"

DB = Sequel.sqlite
Sequel.extension :migration
Sequel::Migrator.run(DB, File.expand_path("../db/migrations", __dir__))

require_relative "../lib/account"
require_relative "../lib/transaction"
require_relative "../lib/lunch_money_client"
require_relative "../lib/bank_sync"

LOGGER = Logger.new(nil)
LUNCH_MONEY_CONFIG = {access_token: "offline-test-token"}.freeze

class StubLunchMoneyHTTP
  Response = Struct.new(:code, :body)
  attr_accessor :use_ssl
  attr_reader :requests, :saved

  def initialize
    @requests = []
    @saved = {}
    @responses = []
  end

  def respond(code, body)
    @responses << ->(_) { Response.new(code, body.is_a?(String) ? body : JSON.generate(body)) }
  end

  def accept_and_lose_response
    @responses << ->(transaction) {
      key = transaction.values_at("manual_account_id", "external_id")
      @saved[key] = transaction.merge("id" => 101)
      raise EOFError, "Connection closed before the response arrived"
    }
  end

  def request(request)
    @requests << request
    handler = @responses.shift || raise("Unexpected HTTP request")
    handler.call(JSON.parse(request.body).fetch("transactions").fetch(0))
  end
end

def assert_equal(expected, actual)
  return if expected.eql?(actual)

  raise "Expected #{expected.inspect}, got #{actual.inspect}"
end

def expect_synced(row)
  row.refresh
  raise "Transaction #{row.id} is still unsynced: #{row.error}" unless row.synced_at
  assert_equal(nil, row.error)
end

def expect_error(row, pattern)
  row.refresh
  assert_equal(nil, row.synced_at)
  raise "Expected #{pattern.inspect}, got #{row.error.inspect}" unless pattern.match?(row.error)
end

def booked_transaction(account, id, amount, **details)
  transaction = Transaction.new(account_id: account.id, external_id: id, error: "Previous sync error")
  transaction.data = {
    "transactionId" => id,
    "bookingDate" => "2026-12-01",
    "transactionAmount" => {"amount" => amount, "currency" => "SEK"}
  }.merge(details.transform_keys(&:to_s))
  transaction.save
end

def assert_request(request, transaction)
  assert_equal("POST", request.method)
  assert_equal("/v2/transactions", request.path)
  assert_equal("Bearer offline-test-token", request["Authorization"])
  assert_equal("application/json", request["Content-Type"])
  assert_equal({"transactions" => [transaction], "apply_rules" => true}, JSON.parse(request.body))
end

http = StubLunchMoneyHTTP.new
Net::HTTP.define_singleton_method(:new) do |host, port|
  assert_equal("api.lunchmoney.dev", host)
  assert_equal(443, port)
  http
end

sync = BankSync.allocate
sync.instance_variable_set(:@lunch_money, LunchMoneyClient.new)
account = Account.create(account_id: "bank-account", lunch_money_id: "004321")
deposit = booked_transaction(account, "deposit", "125.00", remittanceInformationUnstructuredArray: ["Incoming", "Transfer"],
  remittanceInformationUnstructured: "Ignored")
purchase = booked_transaction(account, "purchase", "-125.00", valueDate: "2026-12-02", creditorName: "Shop",
  remittanceInformationUnstructuredArray: ["Ignored"])

purchase_payload = {
  "amount" => "125.00", "external_id" => "purchase", "currency" => "sek", "date" => "2026-12-02",
  "status" => "unreviewed", "manual_account_id" => 4321, "payee" => "Shop"
}
deposit_payload = purchase_payload.merge(
  "amount" => "-125.00", "external_id" => "deposit", "date" => "2026-12-01", "payee" => "Incoming, Transfer"
)
http.accept_and_lose_response
http.respond("201", {transactions: [deposit_payload.merge("id" => 102)], skipped_duplicates: []})

sync.push_transactions
assert_equal(2, http.requests.size)
assert_equal(true, http.use_ssl)
assert_request(http.requests[0], purchase_payload)
assert_request(http.requests[1], deposit_payload)
expect_error(purchase, /Connection closed/)
expect_synced(deposit)
existing = http.saved.fetch([4321, "purchase"])
duplicate = {
  reason: "duplicate_external_id", request_transactions_index: 0,
  existing_transaction_id: existing.fetch("id"), request_transaction: purchase_payload
}
http.respond("201", {transactions: [], skipped_duplicates: [duplicate]})

sync.push_transactions
assert_equal(3, http.requests.size)
assert_request(http.requests.last, purchase_payload)
assert_equal(1, http.saved.size)
expect_synced(purchase)
expect_synced(deposit)

retry_row = booked_transaction(account, "retry", "-999999999999.0001")
retry_payload = purchase_payload.merge(
  "amount" => "999999999999.0001", "external_id" => "retry", "date" => "2026-12-01"
).except("payee")
retry_duplicate = duplicate.merge(request_transaction: retry_payload)

[
  ["400", {message: "Request Validation Failure", errors: [{errMsg: "invalid field"}]}, /HTTP 400.*invalid field/],
  ["201", {transactions: [], skipped_duplicates: []}, /201.*does not confirm/],
  ["201", "", /201.*invalid JSON/],
  ["201", "null", /201.*does not confirm/],
  ["201", {transactions: [retry_payload.merge("id" => 103)], skipped_duplicates: [retry_duplicate]}, /201.*does not confirm/],
  ["201", {transactions: [], skipped_duplicates: [duplicate]}, /201.*does not confirm/],
  ["201", {transactions: [], skipped_duplicates: [retry_duplicate.merge(request_transactions_index: 1)]}, /201.*does not confirm/],
  ["201", {transactions: [], skipped_duplicates: [retry_duplicate.merge(reason: "duplicate_payee_amount_date")]}, /201.*does not confirm/],
  ["201", {transactions: [retry_payload.merge("id" => 103, "manual_account_id" => 5678)], skipped_duplicates: []}, /201.*does not confirm/]
].each do |code, body, error|
  previous_count = http.requests.size
  http.respond(code, body)
  sync.push_transactions
  assert_equal(previous_count + 1, http.requests.size)
  assert_request(http.requests.last, retry_payload)
  expect_error(retry_row, error)
end

[
  nil, "", "4321.0", "4321xyz", "4_321", "0", "-1"
].each do |invalid_mapping|
  previous_count = http.requests.size
  account.update(lunch_money_id: invalid_mapping)
  sync.push_transactions
  assert_equal(previous_count, http.requests.size)
  expect_error(retry_row, /invalid Lunch Money manual account mapping/)
end

account.update(lunch_money_id: "4321")
previous_count = http.requests.size
http.respond("201", {transactions: [retry_payload.merge("id" => 103)], skipped_duplicates: []})
sync.push_transactions
assert_equal(previous_count + 1, http.requests.size)
expect_synced(retry_row)

other_account = Account.create(account_id: "other-account", lunch_money_id: "5678", status: "READY",
  last_synced_at: Time.at(0))
nordigen = Object.new
nordigen.define_singleton_method(:get_account_transactions) do |account_id|
  assert_equal("other-account", account_id)
  booked = purchase.data.except("creditorName").merge(
    "remittanceInformationUnstructuredArray" => [],
    "remittanceInformationUnstructured" => "Shop from remittance"
  )
  {"transactions" => {"booked" => [booked]}}
end
sync.instance_variable_set(:@nordigen, nordigen)
2.times do
  other_account.update(last_synced_at: Time.at(0))
  sync.fetch_transactions
end
other_purchase = Transaction.where(account_id: other_account.id, external_id: "purchase").all
assert_equal(1, other_purchase.size)
other_payload = purchase_payload.merge("manual_account_id" => 5678, "payee" => "Shop from remittance")
http.respond("201", {transactions: [other_payload.merge("id" => 104)], skipped_duplicates: []})
sync.push_transactions
assert_request(http.requests.last, other_payload)
expect_synced(other_purchase.first)

puts "Lunch Money v2 offline assertions passed"
