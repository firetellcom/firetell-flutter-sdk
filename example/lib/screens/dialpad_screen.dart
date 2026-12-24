import 'package:firetell_flutter_sdk/firetell_flutter_sdk.dart';
import 'package:flutter/material.dart';

import 'call_screen.dart';
import 'video_call_screen.dart';

/// Dial pad screen for making outbound calls.
class DialpadScreen extends StatefulWidget {
  const DialpadScreen({super.key, required this.client});

  final FiretellClient client;

  @override
  State<DialpadScreen> createState() => _DialpadScreenState();
}

class _DialpadScreenState extends State<DialpadScreen> {
  final TextEditingController _numberController = TextEditingController();
  bool _calling = false;
  bool _loadingNumbers = false;
  List<PhoneNumber> _phoneNumbers = <PhoneNumber>[];
  String? _selectedCallerId;

  @override
  void initState() {
    super.initState();
    _loadPhoneNumbers();
  }

  @override
  void dispose() {
    _numberController.dispose();
    super.dispose();
  }

  Future<void> _loadPhoneNumbers() async {
    setState(() => _loadingNumbers = true);
    try {
      final List<PhoneNumber> numbers = await widget.client.getPhoneNumbers();
      if (!mounted) return;
      setState(() {
        _phoneNumbers = numbers;
        // Auto-select first outbound-enabled number if available
        final PhoneNumber? defaultOutbound = numbers
            .where((PhoneNumber n) => n.enableOutbound)
            .firstOrNull ?? numbers.firstOrNull;
        if (defaultOutbound != null) {
          _selectedCallerId = defaultOutbound.number;
        }
      });
    } catch (e) {
      // Best effort — agent can still make extension calls
    } finally {
      if (mounted) setState(() => _loadingNumbers = false);
    }
  }

  void _appendDigit(String digit) {
    _numberController.text += digit;
  }

  void _backspace() {
    final String text = _numberController.text;
    if (text.isNotEmpty) {
      _numberController.text = text.substring(0, text.length - 1);
    }
  }

  Future<void> _makeCall({bool isVideo = false}) async {
    final String to = _numberController.text.trim();
    if (to.isEmpty) return;

    setState(() => _calling = true);

    try {
      final OutboundCall call = await widget.client.makeOutboundCall(
        to: to,
        from: _selectedCallerId,
        isVideo: isVideo,
      );

      if (!mounted) return;

      Navigator.of(context).pushReplacement(
        MaterialPageRoute<void>(
          builder: (_) => isVideo
              ? VideoCallScreen(call: call)
              : CallScreen(call: call),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _calling = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Call failed: $e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    const List<List<String>> digits = <List<String>>[
      <String>['1', '2', '3'],
      <String>['4', '5', '6'],
      <String>['7', '8', '9'],
      <String>['*', '0', '#'],
    ];

    return Scaffold(
      appBar: AppBar(title: const Text('Dial Pad')),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            children: <Widget>[
              // Caller ID selector (DID)
              if (_loadingNumbers)
                const Padding(
                  padding: EdgeInsets.only(bottom: 12),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: <Widget>[
                      SizedBox(
                        height: 16,
                        width: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      SizedBox(width: 8),
                      Text(
                        'Loading caller IDs...',
                        style: TextStyle(fontSize: 12),
                      ),
                    ],
                  ),
                )
              else if (_phoneNumbers.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 16),
                  child: DropdownButtonFormField<String?>(
                    initialValue: _selectedCallerId,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Caller ID (From)',
                      prefixIcon: Icon(Icons.phone_forwarded),
                      contentPadding:
                          EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      border: OutlineInputBorder(),
                    ),
                    items: <DropdownMenuItem<String?>>[
                      const DropdownMenuItem<String?>(
                        value: null,
                        child: Text('Default (Extension)'),
                      ),
                      ..._phoneNumbers.map(
                        (PhoneNumber p) => DropdownMenuItem<String?>(
                          value: p.number,
                          child: Text(
                            p.displayLabel,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ],
                    onChanged: (String? val) => setState(() => _selectedCallerId = val),
                  ),
                ),

              // Number display
              TextField(
                controller: _numberController,
                decoration: InputDecoration(
                  hintText: 'Enter number or extension',
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    onPressed: _backspace,
                    icon: const Icon(Icons.backspace_outlined),
                  ),
                ),
                style: const TextStyle(
                  fontSize: 24,
                  fontFamily: 'monospace',
                  letterSpacing: 2,
                ),
                textAlign: TextAlign.center,
                readOnly: true,
              ),
              const SizedBox(height: 24),

            // Digit grid
            ...digits.map(
              (List<String> row) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: row
                      .map(
                        (String digit) => Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          child: SizedBox(
                            width: 72,
                            height: 56,
                            child: OutlinedButton(
                              onPressed: () => _appendDigit(digit),
                              child: Text(
                                digit,
                                style: const TextStyle(fontSize: 22),
                              ),
                            ),
                          ),
                        ),
                      )
                      .toList(),
                ),
              ),
            ),
            const SizedBox(height: 24),

            // Call buttons (Audio & Video)
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                // Audio call
                SizedBox(
                  width: 64,
                  height: 64,
                  child: FloatingActionButton(
                    heroTag: 'audio_call_btn',
                    onPressed:
                        _calling ? null : () => _makeCall(isVideo: false),
                    backgroundColor: Colors.green,
                    child: _calling
                        ? const SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Icon(Icons.call, size: 28, color: Colors.white),
                  ),
                ),
                const SizedBox(width: 32),
                // Video call
                SizedBox(
                  width: 64,
                  height: 64,
                  child: FloatingActionButton(
                    heroTag: 'video_call_btn',
                    onPressed:
                        _calling ? null : () => _makeCall(isVideo: true),
                    backgroundColor:
                        Theme.of(context).colorScheme.primary,
                    child: const Icon(Icons.videocam,
                        size: 28, color: Colors.white),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
}
