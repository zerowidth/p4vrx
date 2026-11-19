# Tang Nano 20K gateware with the open toolchain (yosys, nextpnr-himbaechel, apicula, openFPGALoader).

FPGA_DEVICE = "GW2AR-LV18QN88C8/I7"
FPGA_FAMILY = "GW2A-18C"
FPGA_BOARD_DIR = "fpga/boards/tangnano20k"
FPGA_TOP = ENV.fetch("TOP", "safe_top")
FPGA_BUILD = "fpga/build"
FPGA_BITSTREAM = "#{FPGA_BUILD}/#{FPGA_TOP}.fs"

# The OSS CAD Suite pinned in mise.toml; on PATH when mise is active, else found through mise.
def fpga_tool(name)
  found = ENV["PATH"].split(File::PATH_SEPARATOR).map { |d| File.join(d, name) }.find { |p| File.executable?(p) }
  found ||= IO.popen(["mise", "which", name], err: File::NULL, &:read).strip
  found.empty? ? abort("#{name} not found; run mise install") : found
end

# openFPGALoader sometimes hangs at "Erase SRAM"; reconfiguring the FPGA from flash (-r) clears it.
# The Nano by its BL616's serial when P4VRX_NANO_SERIAL is set; with several and none pinned, refuse.
def nano_args
  pin = pin_env("P4VRX_NANO_SERIAL")
  return ["--ftdi-serial", pin] if pin && !pin.empty?

  serials = usb_ports.select { |_, i, _| i == "0403:6010" }.map(&:last).uniq
  abort "several Nanos (serials #{serials.join(", ")}); set P4VRX_NANO_SERIAL in mise.local.toml" if serials.size > 1
  []
end

def fpga_loader_once(args, seconds)
  cmd = [fpga_tool("openFPGALoader"), "-b", "tangnano20k", *nano_args, *args]
  puts cmd.join(" ")
  pid = Process.spawn(*cmd)
  deadline = Time.now + seconds
  until Process.wait(pid, Process::WNOHANG)
    if Time.now > deadline
      Process.kill("TERM", pid)
      Process.wait(pid)
      return :timeout
    end
    sleep 0.2
  end
  $?.success? ? :ok : :failed
end

def fpga_loader(*args, seconds: 20)
  result = fpga_loader_once(args, seconds)
  if result == :timeout
    warn "openFPGALoader timed out after #{seconds} s; reconfiguring from flash and retrying"
    fpga_loader_once(["-r"], 10)
    result = fpga_loader_once(args, seconds)
  end
  abort "openFPGALoader #{result}" unless result == :ok
end

namespace :fpga do
  sources = Dir["#{FPGA_BOARD_DIR}/*.v", "#{FPGA_BOARD_DIR}/*.cst", "#{FPGA_BOARD_DIR}/*.sdc", "#{FPGA_BOARD_DIR}/*.seed", "fpga/rtl/**/*.v"]

  desc "Synthesise, place and route, and pack #{FPGA_BITSTREAM} (TOP=module, default safe_top)"
  task build: FPGA_BITSTREAM

  file FPGA_BITSTREAM => sources + [__FILE__] do
    mkdir_p FPGA_BUILD
    verilog = sources.grep(/\.v\z/)
    json = "#{FPGA_BUILD}/#{FPGA_TOP}.json"
    pnr = "#{FPGA_BUILD}/#{FPGA_TOP}_pnr.json"
    sh fpga_tool("yosys"), "-q", "-l", "#{FPGA_BUILD}/yosys.log", "-p",
       "read_verilog #{verilog.join(" ")}; synth_gowin -top #{FPGA_TOP} -json #{json}; stat"
    # The demod and sync run at 40 MHz, nextpnr's target for every clock but those a TOP.sdc beside the .cst names.
    # A TOP.seed holds the placer seed for an image near nextpnr's ceiling, where only some seeds place and meet timing.
    sdc = "#{FPGA_BOARD_DIR}/#{FPGA_TOP}.sdc"
    seed_file = "#{FPGA_BOARD_DIR}/#{FPGA_TOP}.seed"
    seed = File.exist?(seed_file) ? ["--seed", File.read(seed_file).strip] : []
    sh fpga_tool("nextpnr-himbaechel"), "--json", json, "--write", pnr,
       "--device", FPGA_DEVICE, "--vopt", "family=#{FPGA_FAMILY}",
       "--vopt", "cst=#{FPGA_BOARD_DIR}/#{FPGA_TOP}.cst", "--freq", "40", *(File.exist?(sdc) ? ["--sdc", sdc] : []), *seed,
       "--report", "#{FPGA_BUILD}/report.json", "--log", "#{FPGA_BUILD}/nextpnr.log", "-q"
    sh fpga_tool("gowin_pack"), "-d", FPGA_FAMILY, "-o", FPGA_BITSTREAM, pnr
  end

  desc "Place and route TOP with seeds 1..N (N=8) at once, and write the first that places and meets timing to TOP.seed"
  task :seeds do
    mkdir_p FPGA_BUILD
    verilog = Dir["#{FPGA_BOARD_DIR}/*.v", "fpga/rtl/**/*.v"]
    json = "#{FPGA_BUILD}/#{FPGA_TOP}.json"
    sh fpga_tool("yosys"), "-q", "-l", "#{FPGA_BUILD}/yosys.log", "-p",
       "read_verilog #{verilog.join(" ")}; synth_gowin -top #{FPGA_TOP} -json #{json}"
    sdc = "#{FPGA_BOARD_DIR}/#{FPGA_TOP}.sdc"
    n = Integer(ENV.fetch("N", "8"))
    pids = (1..n).to_h do |k|
      cmd = [fpga_tool("nextpnr-himbaechel"), "--json", json, "--device", FPGA_DEVICE, "--vopt", "family=#{FPGA_FAMILY}",
             "--vopt", "cst=#{FPGA_BOARD_DIR}/#{FPGA_TOP}.cst", "--freq", "40", *(File.exist?(sdc) ? ["--sdc", sdc] : []),
             "--seed", k.to_s, "--log", "#{FPGA_BUILD}/seed#{k}.log", "-q"]
      [k, Process.spawn(*cmd, out: File::NULL, err: File::NULL)]
    end
    good = pids.select { |_, pid| Process.wait2(pid)[1].success? }.keys.sort
    pids.each_key do |k|
      clocks = File.read("#{FPGA_BUILD}/seed#{k}.log").scan(/Max frequency for clock\s+'([^']+)': ([0-9.]+) MHz/).reverse.uniq(&:first).reverse
      puts "seed #{k}: #{good.include?(k) ? "ok" : "fails"} #{clocks.map { |c, f| "#{c} #{f}" }.join(", ")}"
    end
    abort "no seed of 1..#{n} places and meets timing" if good.empty?
    File.write("#{FPGA_BOARD_DIR}/#{FPGA_TOP}.seed", "#{good.first}\n")
    puts "#{FPGA_TOP}.seed: #{good.first}"
  end

  desc "Load #{FPGA_BITSTREAM} into the Nano's SRAM (lost at power off)"
  task load: :build do
    fpga_loader FPGA_BITSTREAM
  end

  desc "Write #{FPGA_BITSTREAM} to the Nano's flash (kept across power cycles)"
  task flash: :build do
    fpga_loader "-f", "--verify", FPGA_BITSTREAM, seconds: 90
  end

  desc "List the cables and FPGA openFPGALoader sees on the Nano"
  task :detect do
    sh fpga_tool("openFPGALoader"), "--detect", "-b", "tangnano20k", *nano_args
  end
end
