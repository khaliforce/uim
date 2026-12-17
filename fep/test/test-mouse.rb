# Copyright (c) 2026 uim Project https://github.com/uim/uim
#
# All rights reserved.
#
# Redistribution and use in source and binary forms, with or without
# modification, are permitted provided that the following conditions
# are met:
#
# 1. Redistributions of source code must retain the above copyright
#    notice, this list of conditions and the following disclaimer.
# 2. Redistributions in binary form must reproduce the above copyright
#    notice, this list of conditions and the following disclaimer in the
#    documentation and/or other materials provided with the distribution.
# 3. Neither the name of authors nor the names of its contributors
#    may be used to endorse or promote products derived from this software
#    without specific prior written permission.
#
# THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS ``AS
# IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
# THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
# PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE COPYRIGHT HOLDERS OR
# CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
# EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
# PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS;
# OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY,
# WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR
# OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF
# ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

require "fileutils"
require "pty"
require "rbconfig"
require "socket"
require "test/unit"
require "tmpdir"

class FEPMouseTest < Test::Unit::TestCase
  MOVE = "\e[<35;89;17M"
  WHEEL = "\e[<65;144;30M"

  # Record the bytes received by the child separately from the displayed preedit.
  CHILD = <<~'RUBY'
    STDIN.raw!
    File.open(ARGV.fetch(0), "ab") do |output|
      output.sync = true
      STDOUT.write("READY")
      STDOUT.flush
      loop do
        data = STDIN.readpartial(4096)
        if data == "\e"
          # Timestamp receipt before the parent's polling interval adds latency.
          File.write(ARGV[0] + ".time", Process.clock_gettime(Process::CLOCK_MONOTONIC))
        end
        output.write(data)
      end
    end
  RUBY

  def setup
    Dir.mktmpdir do |directory|
      # Avoid starting an installed uim-helper-server during the test.
      socket_dir = File.join(directory, "uim", "socket")
      FileUtils.mkdir_p(socket_dir, mode: 0700)
      helper = UNIXServer.new(File.join(socket_dir, "uim-helper"))
      keys = File.join(directory, "keys.scm")
      File.write(keys, <<~SCHEME)
        (define-key byeoru-on-key? '("<Control> "))
        (define-key byeoru-latin-key? '("<Control> "))
      SCHEME
      env = {
        "TERM" => "linux",
        "LC_ALL" => "C.UTF-8",
        "XDG_RUNTIME_DIR" => directory,
        "XDG_CONFIG_HOME" => directory,
        "LIBUIM_USER_SCM_FILE" => keys,
        "LIBUIM_VANILLA" => nil,
        "UIM_FEP_PID" => nil,
        "STY" => nil,
        "WINDOW" => nil,
      }
      @output = File.join(directory, "output")
      @display = +"".b
      # Set the window size before uim-fep queries it at startup.
      command = [RbConfig.ruby, "-rio/console", "-e",
                 "STDIN.winsize = [30, 160]; exec(*ARGV)",
                 ENV.fetch("UIM_FEP"), "-u", "byeoru", "-e",
                 RbConfig.ruby, "-rio/console", "-e", CHILD, @output]
      PTY.spawn(env, *command) do |reader, writer, pid|
        @reader = reader.binmode
        @writer = writer.binmode
        @writer.sync = true
        begin
          # AddressSanitizer slows down Scheme initialization before the child starts.
          wait_until("the child process to start", 30) { @display.include?("READY") }
          yield
        ensure
          writer.close
          reader.close
          Process.wait(pid)
        end
      end
    ensure
      helper&.close
    end
  end

  def test_keyboard_input
    expected = +"".b
    ["abc", "\e[A", "\ex", "a" + MOVE + "b"].each do |keys|
      @writer.write(keys)
      assert_output(expected << keys)
    end

    # Wait for each Escape to reach the child before sending the next.
    # Use the fastest sample to tolerate scheduling delays on busy builders.
    times = 5.times.map do
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @writer.write("\e")
      assert_output(expected << "\e")
      Float(File.read(@output + ".time")) - start
    end
    assert_operator(times.min, :<, 0.020, "Escape waited for a mouse report")
  end

  def test_preedit
    @writer.write(MOVE)
    expected = MOVE.b
    assert_output(expected)
    compose("gks")
    [WHEEL, "\e[<0;7;1M\e[<0;7;1m", "\e[M !!", MOVE * 20].each do |event|
      @writer.write(event)
      expected << event
      assert_output(expected)
    end
    @writer.write("rmf\0")
    assert_output(expected + "\uD55C\uAE00".b)
  end

  def test_mixed_and_fragmented_reports
    compose("gk" + MOVE + "s")
    @writer.write(MOVE + WHEEL[0, 5])
    sleep(0.003)
    @writer.write(WHEEL[5..] + "\0")
    assert_output(MOVE * 2 + WHEEL + "\uD55C".b)
  end

  private
  def compose(keys)
    @display.clear
    @writer.write("\0")
    wait_until("Hangul mode") { @display.include?("\uAC00".b) }
    @writer.write(keys)
    wait_until("the Hangul preedit") { @display.include?("\uD55C".b) }
  end

  def assert_output(expected)
    wait_until("input at the child process", 1) { File.size(@output) >= expected.bytesize }
    assert_equal(expected, File.binread(@output))
  end

  def wait_until(step, timeout=6)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until yield
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        flunk("Timed out waiting for #{step} (display #{@display.inspect}, child input #{File.binread(@output).inspect if File.exist?(@output)})")
      end
      next unless @reader.wait_readable(0.01)
      begin
        @display << @reader.readpartial(8192)
      rescue EOFError, Errno::EIO
        flunk("Terminal closed while waiting for #{step} (display #{@display.inspect})")
      end
      # Answer cursor position queries even when split across reads.
      while @display.sub!("\e[6n", "")
        @writer.write("\e[1;1R")
      end
    end
  end
end
