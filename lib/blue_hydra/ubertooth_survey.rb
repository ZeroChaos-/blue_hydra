module BlueHydra
  # Reads one ubertooth-rx -z or ubertooth-scan run line by line and picks out
  # the addresses. The NAP is never known, so it reads 00:00.
  #
  # Both tools list what they found only when the scan ends, but libbtbb prints
  # each UAP as it works it out, on a line that does not say whose it is: it
  # belongs to the packet reported last.
  #
  #   systime=1 ch=39 LAP=9e8b33 err=0 clkn=1 clk_offset=1 s=-50 n=-90 snr=40
  #   UAP = 0x5 found after 6 total packets.
  #   ...
  #   ??:??:05:9E:8B:33
  class UbertoothSurvey
    PACKET_RE = /\Asystime=\d+ ch=[ \d]+ LAP=(\h{6}) /
    UAP_RE    = /\A(?:Correct CRC! )?UAP = 0x(\h{1,2}) found after /
    LISTED_RE = /\A\?\?:\?\?:(\h\h(?::\h\h){3})(?!\S)/

    # The address +line+ completes, or nil.
    def address(line)
      case line
      when PACKET_RE
        @lap = $1
        nil
      when UAP_RE
        "00:00:#{($1.rjust(2, '0') + @lap).scan(/../).join(':').upcase}" if @lap
      when LISTED_RE
        "00:00:#{$1.upcase}"
      end
    end
  end
end
