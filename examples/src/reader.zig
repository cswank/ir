const std = @import("std");
const microzig = @import("microzig");
const ir = @import("ir");

const rp2xxx = microzig.hal;
const rptime = rp2xxx.time;
const time = microzig.drivers.time;
const gpio = rp2xxx.gpio;

const led = gpio.num(25);
const ir_input = gpio.num(10);

const uart = rp2xxx.uart.instance.num(0);
const tx_pin = gpio.num(0);
const baud_rate = 115200;

pub const panic = microzig.panic;

pub const std_options = microzig.std_options(.{
    .log_level = .debug,
    .logFn = rp2xxx.uart.log,
});

pub const microzig_options: microzig.Options = .{
    .interrupts = .{ .IO_IRQ_BANK0 = .{ .c = &callback } },
};

comptime {
    _ = microzig.export_startup();
}

var t1: time.Absolute = undefined;
var parser = ir.NEC{};

// Written by the interrupt handler, consumed by main.  Only touch it with
// interrupts disabled, through `pendingPtr()`.
var pending: ?(ir.Error!ir.Message) = null;

fn pendingPtr() *volatile ?(ir.Error!ir.Message) {
    return &pending;
}

fn callback() linksection(".ram_text") callconv(.c) void {
    var iter = gpio.IrqEventIter{};
    while (iter.next()) |e| {
        switch (e.pin) {
            ir_input => {
                const t2 = rptime.get_time_since_boot();
                if (parser.put(t2.diff(t1).to_us())) {
                    pendingPtr().* = parser.value();
                }
                t1 = t2;
            },
            else => {},
        }
    }
}

fn checkIR(result: ir.Error!ir.Message) void {
    const msg = result catch |err| {
        std.log.debug("value() error: {}", .{err});
        blink(5);
        return;
    };

    std.log.debug("addr: {x:0>2}, cmd: {x:0>2}, repeat: {}", .{ msg.address, msg.command, msg.repeat });
    if (!msg.repeat) led.toggle();
}

fn blink(n: u4) void {
    for (0..@as(usize, n) * 2) |_| {
        led.toggle();
        rptime.sleep_ms(250);
    }
}

pub fn main() !void {
    init();
    while (true) {
        // Check and sleep with interrupts masked so a message that arrives
        // between the check and the wfi still wakes us up.
        microzig.interrupt.disable_interrupts();
        const result = pendingPtr().*;
        pendingPtr().* = null;
        if (result == null) microzig.cpu.wfi();
        microzig.interrupt.enable_interrupts();

        if (result) |r| checkIR(r);
    }
}

fn init() void {
    ir_input.set_function(.sio);
    ir_input.set_direction(.in);
    ir_input.set_pull(.up);

    led.set_function(.sio);
    led.set_direction(.out);

    tx_pin.set_function(.uart);

    uart.apply(.{
        .baud_rate = baud_rate,
        .clock_config = rp2xxx.clock_config,
    });

    rp2xxx.uart.init_logger(uart);

    // enable the edge interrupt last, once t1 and the logger are ready
    t1 = rptime.get_time_since_boot();
    ir_input.set_irq_enabled(gpio.IrqEvents{ .fall = 1, .rise = 1 }, true);
    microzig.interrupt.enable(.IO_IRQ_BANK0);
}
