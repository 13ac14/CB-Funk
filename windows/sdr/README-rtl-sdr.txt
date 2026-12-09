rtlsdr.dll (x64) - Empfang mit RTL-SDR-Sticks (z. B. RTL-SDR Blog V3)

Herkunft: RTL-SDR Blog, Release V1.4.1 (Release.zip, Ordner x64), unveraendert
  https://github.com/rtlsdrblog/rtl-sdr-blog/releases/tag/V1.4.1
Quelltext: https://github.com/rtlsdrblog/rtl-sdr-blog/tree/V1.4.1
  (Ableitung von osmocom rtl-sdr, https://gitea.osmocom.org/sdr/rtl-sdr;
   libusb ist statisch eingebunden, https://github.com/libusb/libusb)
Lizenz: GNU General Public License Version 2 (siehe COPYING-rtl-sdr.txt);
  libusb: GNU LGPL 2.1.

CB-Funk laedt die Bibliothek nur zur Laufzeit (dart:ffi), um den Stick
anzusteuern. Fuer den Stick muss Interface 0 den WinUSB-Treiber haben.
