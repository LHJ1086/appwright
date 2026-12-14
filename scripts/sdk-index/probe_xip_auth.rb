#!/usr/bin/env ruby
# frozen_string_literal: true

# Phase 0 probe: can the blackpaw-fastlane Apple ID session (FASTLANE_SESSION) fetch the first
# bytes of an Xcode .xip from download.developer.apple.com, non-interactively?
#
#   FASTLANE_SESSION='op://blackpaw studio/rknixum7ahvibl7tuqx6kykgam/FASTLANE_SESSION' \
#   BUNDLE_GEMFILE=~/.leo/agents/blackpaw-fastlane/Gemfile \
#     op run -- bundle exec ruby scripts/sdk-index/probe_xip_auth.rb [--inspect] [URL ...]
#
# --portal-login: instead of the stored (App Store Connect) session, log in to the Developer
# Portal with the library's Twilio SMS reader (one SMS login) and use that session in memory
# only; nothing is written to 1Password or disk. Run from the library's bundle, no `op run` needed:
#   BUNDLE_GEMFILE=~/.leo/agents/blackpaw-fastlane/Gemfile bundle exec ruby probe_xip_auth.rb --portal-login
#
# The session never leaves memory and no cookie value is printed: only names, domains and HTTP
# status. Apple-request budget: 2 per URL (download-path mint, ranged GET).
require 'yaml'
require 'net/http'
require 'uri'
require 'http/cookie'

XAR_MAGIC = 'xar!'
MINT_HOST = 'https://developerservices2.apple.com/services/download'
DEFAULT_URL = 'https://download.developer.apple.com/Developer_Tools/Xcode_27.2/Xcode_27.2.xip'
REQUEST_TIMEOUT = 30
USER_AGENT = 'Appwright-sdk-index-probe'

# FASTLANE_SESSION is a single-line YAML dump of HTTP::Cookie objects ("\n" escaped as backslash-n).
def load_session(raw)
  yaml = raw.gsub('\\n', "\n")
  YAML.safe_load(yaml, permitted_classes: [HTTP::Cookie, Time], aliases: true)
end

def cookie_header(cookies, uri)
  cookies.select { |c| c.valid_for_uri?(uri) && !c.expired? }.map { |c| "#{c.name}=#{c.value}" }.join('; ')
end

def get(uri, headers)
  req = Net::HTTP::Get.new(uri)
  headers.each { |k, v| req[k] = v unless v.to_s.empty? }
  Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: REQUEST_TIMEOUT, read_timeout: REQUEST_TIMEOUT) do |http|
    http.request(req)
  end
end

def set_cookie_names(res)
  (res.get_fields('set-cookie') || []).map { |c| c.split('=', 2).first }
end

# Step 1: exchange the session for the short-lived ADCDownloadAuth cookie (xcodes' approach).
def mint_download_auth(cookies, url)
  path = URI(url).path.sub(%r{\Ahttps?://[^/]+}, '')
  uri = URI("#{MINT_HOST}?path=#{URI.encode_www_form_component(path)}")
  res = get(uri, 'Cookie' => cookie_header(cookies, uri), 'User-Agent' => USER_AGENT)
  names = set_cookie_names(res)
  puts "mint #{uri.host}: HTTP #{res.code}, Set-Cookie names=#{names.inspect}"
  auth = (res.get_fields('set-cookie') || []).find { |c| c.start_with?('ADCDownloadAuth=') }
  auth&.split(';', 2)&.first
end

# Step 2: ranged GET of the first KiB; success is 206 + XAR magic + Content-Range total.
def probe_range(url, auth_cookie, session_cookies)
  uri = URI(url)
  header = [auth_cookie, cookie_header(session_cookies, uri)].compact.reject(&:empty?).join('; ')
  res = get(uri, 'Range' => 'bytes=0-1023', 'Cookie' => header, 'User-Agent' => USER_AGENT)
  body = res.body.to_s.b
  total = res['content-range'].to_s[%r{/(\d+)\z}, 1]
  magic = body[0, 4]
  ok = res.code == '206' && magic == XAR_MAGIC
  puts "range #{File.basename(uri.path)}: HTTP #{res.code}, magic=#{magic.inspect}, " \
       "content-range-total=#{total.inspect}, location=#{res['location'].inspect[0, 80]}"
  [ok, total]
end

def portal_login_cookies
  lib = File.expand_path(ENV.fetch('BLACKPAW_FASTLANE_PATH', '~/.leo/agents/blackpaw-fastlane'))
  require File.join(lib, 'fastlane/actions/support/blackpaw/session/live')
  session = Blackpaw::Session
  settings = session::Settings.from_env(ENV)
  store = session::Live.store(settings)
  session::Live.load_spaceship
  session::TwoFactorHook.install!(Spaceship::Client)
  ENV['SPACESHIP_2FA_SMS_DEFAULT_PHONE_NUMBER'] = settings.phone
  yaml = session::SpaceshipHardening.with_private_cookie_dir do
    session::TwoFactorHook.with_scope(source: session::Live.code_source(store, settings)) do
      Spaceship::Portal.login(settings.user, store.read_password)
      Spaceship::Portal.client.store_cookie
    end
  end
  YAML.safe_load(yaml, permitted_classes: [HTTP::Cookie, Time], aliases: true)
end

portal_login = ARGV.delete('--portal-login')
cookies = if portal_login
            portal_login_cookies
          else
            load_session(ENV['FASTLANE_SESSION'] || abort('FASTLANE_SESSION not set (run under op run)'))
          end
puts 'session cookies: ' + cookies.map { |c| "#{c.name}@#{c.domain}(exp #{c.expires&.utc&.iso8601 || 'session'})" }.join(', ')
inspect_only = ARGV.delete('--inspect')
exit 0 if inspect_only

urls = ARGV.empty? ? [DEFAULT_URL] : ARGV
results = urls.map do |url|
  auth = mint_download_auth(cookies, url)
  puts "ADCDownloadAuth minted: #{!auth.nil?}"
  ok, total = probe_range(url, auth, cookies)
  puts "RESULT #{ok ? 'GO' : 'NO-GO'} total=#{total.inspect} #{url}"
  ok
end
exit(results.all? ? 0 : 1)
