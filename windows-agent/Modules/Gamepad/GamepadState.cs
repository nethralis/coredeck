using System.Buffers.Binary;

namespace CoreDeck.Agent.Modules.Gamepad;

[Flags]
public enum GamepadButtons : ushort
{
    None = 0x0000,
    A = 0x0001,
    B = 0x0002,
    X = 0x0004,
    Y = 0x0008,
    LB = 0x0010,
    RB = 0x0020,
    Back = 0x0040,
    Start = 0x0080,
    L3 = 0x0100,
    R3 = 0x0200,
    DPadUp = 0x0400,
    DPadDown = 0x0800,
    DPadLeft = 0x1000,
    DPadRight = 0x2000,
    Guide = 0x4000
}

/// <summary>
/// Shared binary wire contract between Android native capture and Windows GamepadHostService:
/// - 13-byte Gamepad State packet: [0x47, buttons(u16 LE), lx(i16 LE), ly(i16 LE), rx(i16 LE), ry(i16 LE), lt(u8), rt(u8)]
/// - 5-byte Gyro/Camera Mouse Delta packet: [0x4D, dx(i16 LE), dy(i16 LE)]
/// - 4-byte Direct Keyboard/Mouse Input packet: [0x4B, kind(u8: 0=key, 1=mouseBtn, 2=releaseAll), code(u8: VK or 1..3), pressed(u8: 0|1)]
/// - 4-byte Rumble Feedback packet: [0x52, largeMotor(u8), smallMotor(u8), flags(u8: 1 when stop)]
/// </summary>
public readonly record struct GamepadState(
    ushort Buttons,
    short LeftX,
    short LeftY,
    short RightX,
    short RightY,
    byte LeftTrigger,
    byte RightTrigger)
{
    public const byte PacketMagic = 0x47; // 'G'
    public const int PacketLength = 13;

    public const byte GyroMousePacketMagic = 0x4D; // 'M'
    public const int GyroMousePacketLength = 5;

    public const byte DirectInputPacketMagic = 0x4B; // 'K'
    public const int DirectInputPacketLength = 4;
    public const byte DirectInputKindKey = 0;
    public const byte DirectInputKindMouseButton = 1;
    public const byte DirectInputKindReleaseAll = 2;

    public const byte RumblePacketMagic = 0x52; // 'R'
    public const int RumblePacketLength = 4;

    public static readonly GamepadState Neutral = new(0, 0, 0, 0, 0, 0, 0);

    public bool HasButton(GamepadButtons button) => (Buttons & (ushort)button) != 0;

    public bool IsNeutral =>
        Buttons == 0 &&
        LeftX == 0 &&
        LeftY == 0 &&
        RightX == 0 &&
        RightY == 0 &&
        LeftTrigger == 0 &&
        RightTrigger == 0;

    public static bool TryParsePacket(ReadOnlySpan<byte> packet, out GamepadState state)
    {
        if (packet.Length != PacketLength || packet[0] != PacketMagic)
        {
            state = Neutral;
            return false;
        }

        ushort buttons = BinaryPrimitives.ReadUInt16LittleEndian(packet.Slice(1, 2));
        short leftX = BinaryPrimitives.ReadInt16LittleEndian(packet.Slice(3, 2));
        short leftY = BinaryPrimitives.ReadInt16LittleEndian(packet.Slice(5, 2));
        short rightX = BinaryPrimitives.ReadInt16LittleEndian(packet.Slice(7, 2));
        short rightY = BinaryPrimitives.ReadInt16LittleEndian(packet.Slice(9, 2));
        byte leftTrigger = packet[11];
        byte rightTrigger = packet[12];

        state = new GamepadState(buttons, leftX, leftY, rightX, rightY, leftTrigger, rightTrigger);
        return true;
    }

    public static bool TryParseGyroMousePacket(ReadOnlySpan<byte> packet, out short dx, out short dy)
    {
        if (packet.Length != GyroMousePacketLength || packet[0] != GyroMousePacketMagic)
        {
            dx = 0;
            dy = 0;
            return false;
        }

        dx = BinaryPrimitives.ReadInt16LittleEndian(packet.Slice(1, 2));
        dy = BinaryPrimitives.ReadInt16LittleEndian(packet.Slice(3, 2));
        return true;
    }

    public static bool TryParseDirectInputPacket(
        ReadOnlySpan<byte> packet,
        out byte kind,
        out byte code,
        out bool pressed)
    {
        if (packet.Length != DirectInputPacketLength || packet[0] != DirectInputPacketMagic)
        {
            kind = 0;
            code = 0;
            pressed = false;
            return false;
        }

        byte rawKind = packet[1];
        if (rawKind > DirectInputKindReleaseAll)
        {
            kind = 0;
            code = 0;
            pressed = false;
            return false;
        }

        kind = rawKind;
        code = packet[2];
        pressed = packet[3] != 0;
        return true;
    }

    public static byte[] BuildDirectInputPacket(byte kind, byte code, bool pressed)
    {
        return new byte[]
        {
            DirectInputPacketMagic,
            kind,
            code,
            pressed ? (byte)1 : (byte)0
        };
    }

    public static byte[] BuildRumblePacket(byte largeMotor, byte smallMotor)
    {
        byte flags = (largeMotor == 0 && smallMotor == 0) ? (byte)1 : (byte)0;
        return new byte[] { RumblePacketMagic, largeMotor, smallMotor, flags };
    }

    public byte[] ToPacket()
    {
        var buf = new byte[PacketLength];
        buf[0] = PacketMagic;
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(1, 2), Buttons);
        BinaryPrimitives.WriteInt16LittleEndian(buf.AsSpan(3, 2), LeftX);
        BinaryPrimitives.WriteInt16LittleEndian(buf.AsSpan(5, 2), LeftY);
        BinaryPrimitives.WriteInt16LittleEndian(buf.AsSpan(7, 2), RightX);
        BinaryPrimitives.WriteInt16LittleEndian(buf.AsSpan(9, 2), RightY);
        buf[11] = LeftTrigger;
        buf[12] = RightTrigger;
        return buf;
    }
}
