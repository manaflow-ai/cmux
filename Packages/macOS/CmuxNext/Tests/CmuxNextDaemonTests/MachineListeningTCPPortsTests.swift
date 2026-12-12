import Testing
@testable import CmuxNextDaemon

/// `MachineListeningTCPRequest.ports(in:)` on real tables (captured 2026-12-10 on a fleet Mac and a
/// Linux server; public addresses replaced with documentation ranges). The same fixtures, whole,
/// test cmux-tcp-listeners `listening_ports` in Rust.
struct MachineListeningTCPPortsTests {
    @Test func linuxSSRows() {
        let table = """
        LISTEN 0      128                                 127.0.0.1:49855 0.0.0.0:* users:(("python3",pid=963187,fd=3))
        LISTEN 0      4096                            127.0.0.53%lo:53    0.0.0.0:*
        LISTEN 0      4096   [2001:db8::aa36:883b]%wg0:47959    [::]:*
        LISTEN 0      4096                                     [::]:22       [::]:*
        """
        #expect(MachineListeningTCPRequest.ports(in: table) == [22, 53, 47959, 49855])
    }

    @Test func linuxNetstatRows() {
        let table = """
        Proto Recv-Q Send-Q Local Address           Foreign Address         State
        tcp        0      0 127.0.0.1:49855         0.0.0.0:*               LISTEN
        tcp        0      0 2001:db8::aa36:883b:47959 :::*                    LISTEN
        tcp        0      0 :::22                   :::*                    LISTEN
        """
        #expect(MachineListeningTCPRequest.ports(in: table) == [22, 47959, 49855])
    }

    @Test func macOSNetstatDotSeparatedListenersOnly() {
        let table = """
        Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)
        tcp4       0      0  127.0.0.1.18766        *.*                    LISTEN                 0            0  131072  131072       controller:49429
        tcp4       0      0  192.0.2.33.61578       192.0.2.106.18765      ESTABLISHED         5044          603  131072  131396       controller:49429
        tcp46      0      0  *.3283                 *.*                    LISTEN
        tcp6       0      0  2001:db8::.7319        *.*                    LISTEN
        tcp6       0      0  *.88                   *.*                    LISTEN
        """
        #expect(MachineListeningTCPRequest.ports(in: table) == [88, 3283, 7319, 18766])
    }

    @Test func macOSLsofRows() {
        let table = """
        COMMAND     PID USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
        python3.1  3973 cmux    4u  IPv4 0x4d24a66dadfed552      0t0  TCP 127.0.0.1:63005 (LISTEN)
        cmux       2062 cmux    7u  IPv6 0x9f715db875f9492c      0t0  TCP [2001:db8::ae36:6322]:7319 (LISTEN)
        """
        #expect(MachineListeningTCPRequest.ports(in: table) == [7319, 63005])
    }

    @Test func connectionsAreNotListeners() {
        // What `netstat -ltn` printed on macOS: BSD netstat ignores -l.
        let table = """
        tcp4       0      0  192.0.2.33.61589                              192.0.2.119.4016                              ESTABLISHED
        tcp4       0      0  127.0.0.1.63005                               127.0.0.1.61587                               FIN_WAIT_2
        """
        #expect(MachineListeningTCPRequest.ports(in: table).isEmpty)
    }

    @Test func endpointNeedsAnAddress() {
        #expect(MachineListeningTCPRequest.endpointPort("python3.11") == nil)
        #expect(MachineListeningTCPRequest.endpointPort("0.0.0.0:*") == nil)
        #expect(MachineListeningTCPRequest.endpointPort("fe80::1%lo0.5000") == 5000)
        #expect(MachineListeningTCPRequest.endpointPort("127.0.0.1:70000") == nil)
    }
}
