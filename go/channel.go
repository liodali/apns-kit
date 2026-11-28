package apnskit

import (
	"context"
	"encoding/json"
	"fmt"
	"net/url"
)

// MessageStoragePolicy controls whether APNs stores broadcasts for offline devices.
type MessageStoragePolicy int

// Storage policies.
const (
	NoMessageStored          MessageStoragePolicy = 0
	MostRecentMessageStored  MessageStoragePolicy = 1
)

const channelPushType = "LiveActivity"

// CreatedChannel is a newly created channel.
type CreatedChannel struct {
	ChannelID     string
	ApnsRequestID string
}

// ChannelConfiguration is a channel's configuration.
type ChannelConfiguration struct {
	ChannelID            string
	MessageStoragePolicy MessageStoragePolicy
	PushType             string
	ApnsRequestID        string
}

// ChannelManagementClient manages broadcast channels (iOS 18+). It uses the
// dedicated management hosts (ports 2195 dev / 2196 prod by default).
type ChannelManagementClient struct {
	*Client
}

// NewChannelManagementClient builds a channel management client.
func NewChannelManagementClient(opts ClientOptions) (*ChannelManagementClient, error) {
	port := 443
	switch opts.Host {
	case ProductionChannelManagementHost:
		port = ProductionChannelManagementPort
	case DevelopmentChannelManagementHost:
		port = DevelopmentChannelManagementPort
	}
	c, err := newClient(opts, port)
	if err != nil {
		return nil, err
	}
	return &ChannelManagementClient{Client: c}, nil
}

func appPath(bundleID, resource string) (string, error) {
	if bundleID == "" || contains(bundleID, '/') {
		return "", fmt.Errorf("apnskit: invalid bundle ID %q", bundleID)
	}
	return "/1/apps/" + url.PathEscape(bundleID) + "/" + resource, nil
}

// CreateChannel creates a channel and returns its ID. The storage policy is fixed.
func (c *ChannelManagementClient) CreateChannel(ctx context.Context, bundleID string, policy MessageStoragePolicy, apnsRequestID string) (*CreatedChannel, error) {
	path, err := appPath(bundleID, "channels")
	if err != nil {
		return nil, err
	}
	body, _ := json.Marshal(map[string]any{"message-storage-policy": int(policy), "push-type": channelPushType})
	headers := map[string]string{":method": "POST", ":path": path}
	resp, err := c.send(ctx, headers, apnsRequestID, body, 201)
	if err != nil {
		return nil, err
	}
	channelID := resp.header("apns-channel-id")
	if channelID == "" {
		return nil, fmt.Errorf("apnskit: APNs created a channel but did not return its ID")
	}
	return &CreatedChannel{ChannelID: channelID, ApnsRequestID: resp.header("apns-request-id")}, nil
}

// ReadChannel reads a channel's configuration.
func (c *ChannelManagementClient) ReadChannel(ctx context.Context, bundleID, channelID, apnsRequestID string) (*ChannelConfiguration, error) {
	path, err := appPath(bundleID, "channels")
	if err != nil {
		return nil, err
	}
	headers := map[string]string{":method": "GET", ":path": path, "apns-channel-id": channelID}
	resp, err := c.send(ctx, headers, apnsRequestID, nil, 200)
	if err != nil {
		return nil, err
	}
	var body struct {
		Policy   int    `json:"message-storage-policy"`
		PushType string `json:"push-type"`
	}
	if err := json.Unmarshal(resp.body, &body); err != nil {
		return nil, err
	}
	return &ChannelConfiguration{
		ChannelID:            channelID,
		MessageStoragePolicy: MessageStoragePolicy(body.Policy),
		PushType:             body.PushType,
		ApnsRequestID:        resp.header("apns-request-id"),
	}, nil
}

// DeleteChannel deletes a channel. This cannot be undone.
func (c *ChannelManagementClient) DeleteChannel(ctx context.Context, bundleID, channelID, apnsRequestID string) (string, error) {
	path, err := appPath(bundleID, "channels")
	if err != nil {
		return "", err
	}
	headers := map[string]string{":method": "DELETE", ":path": path, "apns-channel-id": channelID}
	resp, err := c.send(ctx, headers, apnsRequestID, nil, 204)
	if err != nil {
		return "", err
	}
	return resp.header("apns-request-id"), nil
}

// ListChannels lists the IDs of every active channel of an app.
func (c *ChannelManagementClient) ListChannels(ctx context.Context, bundleID, apnsRequestID string) ([]string, string, error) {
	path, err := appPath(bundleID, "all-channels")
	if err != nil {
		return nil, "", err
	}
	headers := map[string]string{":method": "GET", ":path": path}
	resp, err := c.send(ctx, headers, apnsRequestID, nil, 200)
	if err != nil {
		return nil, "", err
	}
	var body struct {
		Channels []string `json:"channels"`
	}
	if len(resp.body) > 0 {
		if err := json.Unmarshal(resp.body, &body); err != nil {
			return nil, "", err
		}
	}
	return body.Channels, resp.header("apns-request-id"), nil
}

func (c *ChannelManagementClient) send(ctx context.Context, headers map[string]string, apnsRequestID string, body []byte, expectedStatus int) (*rawResponse, error) {
	if apnsRequestID != "" {
		headers["apns-request-id"] = apnsRequestID
	}
	resp, err := c.request(ctx, headers, body, nil)
	if err != nil {
		return nil, err
	}
	if resp.statusCode != expectedStatus {
		reason, _ := parseErrorBody(resp.body)
		return nil, &ChannelManagementError{
			StatusCode:    resp.statusCode,
			Reason:        reason,
			ApnsRequestID: resp.header("apns-request-id"),
		}
	}
	return resp, nil
}
